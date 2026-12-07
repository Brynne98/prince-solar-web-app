CREATE OR REPLACE PROCEDURE private.rollup_old_days(IN p_days integer DEFAULT 31, IN p_cap interval DEFAULT '00:01:00'::interval)
 LANGUAGE plpgsql
AS $procedure$
-- SOLAR-790 plan 2: the raw day partitions past p_days go once their blocks hold them; no 5-minute
-- copy is made (readings_5m and strings_5m are gone: plants.inverter_5m, plants.string_5m keep it all).
-- A day with an inverter that has raw rows but no block in it waits in private.rollup_progress; over 24 h
-- waiting raises, for a look by hand.
declare
  cutoff  bigint := extract(epoch from ((now() at time zone 'UTC')::date - p_days)::timestamp at time zone 'UTC')::bigint;
  started timestamptz := clock_timestamp();
  parts jsonb; c record; n_in bigint; short bigint[]; got boolean;
begin
  if not private.jobs_on() then return; end if;   -- a restored copy keeps its raw days (0339)
  if p_days is null or p_days < 1 then
    raise exception 'rollup_old_days: p_days must be 1 or more, got %', p_days;
  end if;
  -- the plant feed's minutes go with the raw days (SOLAR-790 plan 3b): their blocks hold them after
  delete from plants.feed_minute where ts < cutoff;
  commit;
  -- a wait for a partition that is gone (dropped by hand, or by an older run)
  delete from private.rollup_progress g where to_regclass(format('public.%I', g.part_name)) is null;
  commit;

  -- the list first: the loop commits and rolls back, so no cursor stays open across it
  select coalesce(jsonb_agg(to_jsonb(x) order by x.hi, x.parent), '[]') into parts
    from (select p.relname::text as parent, ch.oid::bigint as oid, ch.relname::text as name,
                 private.partbound_epoch(pg_get_expr(ch.relpartbound, ch.oid), 'FROM') as lo,
                 private.partbound_epoch(pg_get_expr(ch.relpartbound, ch.oid), 'TO')   as hi
            from pg_inherits i
            join pg_class ch on ch.oid = i.inhrelid
            join pg_class p  on p.oid  = i.inhparent
           where i.inhparent in ('public.readings'::regclass, 'public.strings'::regclass)) x;
  commit;
  for k in 0 .. jsonb_array_length(parts) - 1 loop
    select * into c from jsonb_to_record(parts->k) as x(parent text, oid bigint, name text, lo bigint, hi bigint);
    exit when clock_timestamp() - started > p_cap;
    continue when c.hi > cutoff;
    -- a monthly, default or open-ended partition: not this job's
    if c.lo is null or c.hi is null or c.hi - c.lo <> 86400 or c.lo % 300 <> 0 then
      raise notice 'rollup_old_days: % is not a day partition, skipped', c.name;
      continue;
    end if;
    -- the plants with an inverter that has raw rows that day and no block of that kind in it (each
    -- inverter: one inverter's blocks must not let another's raw day go; a block up to an hour either
    -- side counts: a poll just after midnight can carry an upload, and its block, from before it)
    if c.parent = 'readings' then
      execute format('select array_agg(distinct r.plant_id) from (select distinct plant_id, sn from public.%I) r
                       where r.plant_id is not null
                         and not exists (select 1 from plants.inverter_5m b where b.plant_id = r.plant_id and b.sn = r.sn
                                            and b.ts >= %s and b.ts < %s)', c.name, c.lo - 3600, c.hi + 3600)
        into short;
    else
      execute format('select array_agg(distinct r.plant_id) from (select distinct plant_id, sn from public.%I) r
                       where r.plant_id is not null
                         and not exists (select 1 from plants.string_5m b where b.plant_id = r.plant_id and b.sn = r.sn
                                            and b.ts >= %s and b.ts < %s)', c.name, c.lo - 3600, c.hi + 3600)
        into short;
    end if;
    if short is not null then
      insert into private.rollup_progress (part_oid, part_name, parent, lo, hi, next_ts, width, redo)
      values (c.oid::oid, c.name, c.parent, c.lo, c.hi, c.lo, 300, short)
      on conflict (part_oid) do update set redo = excluded.redo, updated_at = now();
      commit;
      continue;
    end if;
    execute format('select count(*) from public.%I', c.name) into n_in;

    -- the drop: every lock without waiting, a few tries (a history delete holds the key, shared)
    got := false;
    for i in 1..10 loop
      begin
        execute format('lock table only public.%I in access exclusive mode nowait', c.parent);
        if not pg_try_advisory_xact_lock(8, 651) then
          raise exception 'rollup key busy' using errcode = 'lock_not_available';
        end if;
        if to_regclass(format('public.%I', c.name))::oid = c.oid::oid then
          execute format('lock table public.%I in access exclusive mode nowait', c.name);
          execute format('drop table public.%I', c.name);
          insert into private.partitions_dropped (partition_name, upper_bound, rows_dropped)
          values (c.name, to_timestamp(c.hi), n_in)
          on conflict (partition_name) do update
            set dropped_at = now(), upper_bound = excluded.upper_bound, rows_dropped = excluded.rows_dropped;
        end if;
        delete from private.rollup_progress where part_oid = c.oid::oid;
        got := true;
      exception when lock_not_available then
        got := false;
      end;
      if got then
        commit;
        exit;
      end if;
      rollback;
      perform pg_sleep(0.2);
    end loop;
    if not got then
      raise notice 'rollup_old_days: % busy, drop left for the next run', c.name;
    end if;
  end loop;

  if exists (select 1 from private.rollup_progress g where g.created_at < now() - interval '24 hours') then
    raise exception 'rollup_old_days: % waiting over 24 h: raw rows with no block for plants %',
      (select string_agg(g.part_name, ', ' order by g.lo, g.parent) from private.rollup_progress g
        where g.created_at < now() - interval '24 hours'),
      (select string_agg(distinct p::text, ', ') from private.rollup_progress g, unnest(g.redo) p
        where g.created_at < now() - interval '24 hours');
  end if;
end $procedure$;
