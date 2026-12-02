-- ============================================================================
-- 0323 — the string check reads its 15 days from an index (SOLAR-739).
--
-- api_string_health timed out 4 times in the 24 h before 1 Dec 21:20 SAST (8 s limit). It read the
-- table for every minute of 15 days: 31,582 pages for plant 495944 on 2 Dec, 12,583 of them not in
-- memory: 4.2 s, 0.15 s straight after. On some days it read every plant's rows by the ts key.
-- The function is unchanged. The (plant_id, ts) index now carries the three columns it sums, so a
-- vacuumed day is read from the index alone, whatever other plants share its table pages. A day's
-- table vacuums at about 2% new or dead instead of 20%; the few rows after its
-- last vacuum are still read from the table.
--
-- The pollers write all the while. Each table's index is built on its own and committed, a lock not
-- had in 0.5 s is given up and asked for again (a save waits that long at most, plus the one
-- build), and the old index goes last, once the new one is valid. The block commits as it goes: it
-- needs the file run outside a transaction, as supabase db push does. Safe to run again after a stop.
-- ============================================================================

CREATE OR REPLACE FUNCTION private.ensure_day_partition(p_parent text, p_day date)
 RETURNS boolean
 LANGUAGE plpgsql
 SET search_path TO 'pg_temp'
AS $function$
declare
  lo bigint := extract(epoch from p_day::timestamp at time zone 'UTC')::bigint;
  child text := format('%s_d%s', p_parent, to_char(p_day, 'YYYYMMDD'));
begin
  -- already covered, by a day partition or a monthly one not yet split
  if exists (
    select 1 from pg_inherits i join pg_class c on c.oid = i.inhrelid
     where i.inhparent = ('public.' || p_parent)::regclass
       and private.partbound_epoch(pg_get_expr(c.relpartbound, c.oid), 'FROM') <= lo
       and private.partbound_epoch(pg_get_expr(c.relpartbound, c.oid), 'TO')   >  lo) then
    return false;
  end if;
  execute format('create table public.%I partition of public.%I for values from (%s) to (%s)',
    child, p_parent, lo, lo + 86400);
  execute format('alter table public.%I enable row level security', child);
  execute format('revoke all on public.%I from anon, authenticated', child);
  -- vacuumed early, so the string check reads it from its index alone (SOLAR-739)
  if p_parent = 'strings' then
    execute format('alter table public.%I set (autovacuum_vacuum_scale_factor = 0.02, autovacuum_vacuum_insert_scale_factor = 0.02, autovacuum_vacuum_insert_threshold = 200)', child);
  end if;
  return true;
end $function$;

do $$
declare r record; v_try int; v_ok boolean;
begin
  -- the rollup's and the history delete's key, kept across the commits: no day table is dropped and
  -- no plant's rows are deleted while this runs. Both wait or come back on their next turn
  for v_try in 1..60 loop
    v_ok := pg_try_advisory_lock(8, 651);
    exit when v_ok;
    perform pg_sleep(1);
  end loop;
  if not v_ok then raise exception 'the rollup or a history delete held its key for a minute: run again'; end if;

  for r in
    with p as (select c.relname::text as t from pg_inherits i join pg_class c on c.oid = i.inhrelid where i.inhparent = 'public.strings'::regclass),
    -- without one yet: a day made since a stopped run has the new index already, attached
    q as (select t from p where not exists (
      select 1 from pg_inherits i join pg_index x on x.indexrelid = i.inhrelid
       where i.inhparent = to_regclass('public.strings_plant_ts_cover_idx') and x.indrelid = ('public.' || p.t)::regclass))
    select 0 as o, '' as t, 0 as n, '200ms' as wait, 'create index if not exists strings_plant_ts_cover_idx on only public.strings (plant_id, ts) include (sn, no, power_w)' as cmd
    union all
    -- read first with no lock that holds up a save, so the build reads from memory
    select 1, t, 1, '5s', format('select count(today_kwh) from public.%I', t) from q
    union all
    select 1, t, 2, '500ms', format('create index if not exists %I on public.%I (plant_id, ts) include (sn, no, power_w)', t || '_plant_ts_cover_idx', t) from q
    union all
    select 1, t, 3, '500ms', format('alter index public.strings_plant_ts_cover_idx attach partition public.%I', t || '_plant_ts_cover_idx') from q
    union all
    select 1, t, 4, '5s', format('alter table public.%I set (autovacuum_vacuum_scale_factor = 0.02, autovacuum_vacuum_insert_scale_factor = 0.02, autovacuum_vacuum_insert_threshold = 200)', t) from p
    union all
    select 2, '', 0, '200ms', 'drop index if exists public.strings_plant_ts_idx'
    order by 1, 2, 3
  loop
    if r.o = 2 and not (select i.indisvalid from pg_index i where i.indexrelid = to_regclass('public.strings_plant_ts_cover_idx')) then
      raise exception 'strings_plant_ts_cover_idx is not valid: the old index stays';
    end if;
    for v_try in 1..60 loop
      begin
        perform set_config('lock_timeout', r.wait, true);
        execute r.cmd;
        v_ok := true;
      exception when lock_not_available or deadlock_detected then v_ok := false;
      end;
      commit;
      exit when v_ok;
      perform pg_sleep(0.5);
    end loop;
    if not v_ok then raise exception 'never had its lock: %', r.cmd; end if;
  end loop;
  perform pg_advisory_unlock(8, 651);
end $$;
