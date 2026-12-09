-- SOLAR-866 (857 follow-up): poll_commit keeps the readings and strings of a save in arrays, not two
-- temp tables. Every save made _rd and _st, so each PostgREST backend kept 8 MB of temp buffers and
-- every save wrote and dropped catalog rows (pg_class, pg_attribute), which every backend then
-- reloaded. In the 857 load test the 10 backends grew ~40 -> ~70 MB each between PostgREST's
-- 10-minute connection swaps, and the 1 GB database swapped in each time near the top.
-- Same rows, same order of writes; a string row whose liveness is null is kept, as before.
begin;

CREATE OR REPLACE FUNCTION public.poll_commit(p_account uuid, p_ts bigint, p_readings jsonb, p_strings jsonb, p_agg jsonb, p_meta jsonb, p_inverters jsonb, p_access text, p_expires bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_temp'
AS $function$
declare
  n_readings int := 0;
  n_strings  int := 0;
  gaps       bigint[] := '{}';
  plant_list     bigint[] := '{}';
  a          record;
  prev_ts    bigint;
  rd         public.readings[];
  st         public.strings[];
begin
  -- the rows in arrays, not temp tables (SOLAR-866): two temp tables a call made every
  -- PostgREST backend keep 8 MB of temp buffers and churned the catalog on every save
  rd := array(select x from jsonb_populate_recordset(null::public.readings, coalesce(p_readings, '[]'::jsonb)) x
               where x.plant_id is not null);
  delete from public.readings r using unnest(rd) d where r.ts = p_ts and r.ts = d.ts and r.sn = d.sn;
  insert into public.readings select * from unnest(rd) on conflict do nothing;
  n_readings := cardinality(rd);

  st := array(select x from jsonb_populate_recordset(null::public.strings, coalesce(p_strings, '[]'::jsonb)) x
               where x.plant_id is not null);
  -- Remember every input that has ever produced, and how many inputs each inverter
  -- reports (0061). An input that has never produced is not wired to anything: its
  -- all-zero row is dropped rather than stored every minute. An input that has
  -- produced keeps every row, zeros included, so a string that dies still shows.
  update private.meta m
     set used_strings = (select array_agg(distinct x order by x)
                           from unnest(m.used_strings || array(
                             select t.no from unnest(st) t
                              where t.sn = m.sn and private.string_live(t.volt_v, t.current_a, t.power_w, t.today_kwh))) x)
   where exists (select 1 from unnest(st) t
                  where t.sn = m.sn and not (t.no = any(m.used_strings))
                    and private.string_live(t.volt_v, t.current_a, t.power_w, t.today_kwh));
  update private.meta m set string_slots = c.n
    from (select t.sn, count(*)::int as n from unnest(st) t group by t.sn) c
   where m.sn = c.sn and m.string_slots is distinct from c.n;
  st := array(select t from unnest(st) t
               where private.string_live(t.volt_v, t.current_a, t.power_w, t.today_kwh) is not false
                  or exists (select 1 from plants.meta_info m where m.sn = t.sn and t.no = any(m.used_strings)));
  delete from public.strings s using unnest(st) d where s.ts = p_ts and s.ts = d.ts and s.sn = d.sn and s.no = d.no;
  insert into public.strings select * from unnest(st) on conflict do nothing;
  n_strings := cardinality(st);


  -- SOLAR-790 plan 3b: p_agg is not read (public.agg_minute is no longer written); the plants are
  -- those with a reading saved
  for a in
    select distinct r.plant_id from unnest(rd) r
     -- plant id up: History's queue's one lock order (SOLAR-815, history.gap_queue below)
     order by r.plant_id
  loop
    plant_list := plant_list || a.plant_id;

    -- the plant's last minute read before this one (raw readings, 8 days); past them its newest
    -- block read live's last minute (not history refills), as far back as 31 days
    select max(r.ts) into prev_ts from public.readings r
     where r.plant_id = a.plant_id and r.ts < p_ts and r.ts >= p_ts - 8 * 86400;
    if prev_ts is null then
      select max(b.ts) + 240 into prev_ts from plants.inverter_5m b
       where b.plant_id = a.plant_id and b.sn <> '' and b.live_s > 0 and b.ts >= p_ts - 31 * 86400 and b.ts < p_ts;
    end if;
    if prev_ts is not null and p_ts - prev_ts > 90 then
      insert into private.gaps (plant_id, from_ts, to_ts) values (a.plant_id, prev_ts, p_ts)
      on conflict (plant_id, from_ts) do nothing;
      gaps := gaps || a.plant_id;
      -- SOLAR-378: a hole over 10 minutes is refilled by History (SOLAR-686 H11).
      if p_ts - prev_ts > 600 then
        perform history.gap_queue(a.plant_id, prev_ts, p_ts);
      end if;
    end if;
  end loop;

  perform public.meta_upsert(coalesce(p_meta, '[]'::jsonb));
  perform public.inverters_seed(coalesce(p_inverters, '[]'::jsonb));
  -- the newer token wins: a shard that started on an older token (it slept up to 20 s)
  -- must not overwrite one renewed since (SOLAR-649)
  perform plants.tokens_saved(jsonb_build_array(jsonb_build_object('account', p_account, 'access', p_access, 'expires', p_expires)));
  -- The other logins that can see these plant_list were served this minute too.
  perform plants.logins_served(plant_list, array[p_account]);

  -- SOLAR-790: the 5-minute blocks these readings touch, from each inverter's reading before; after
  -- the inverter list is saved, so a new plant's first minute counts all its inverters. A failed
  -- build must not lose the minute: the nightly rebuild (plants.blocks_nightly) redoes it.
  begin
    -- an inverter whose hold is not learned yet (no row, or under 50 gaps and 10 minutes old), or
    -- whose row is over 2 hours old (back after a silence the hourly job skipped), has it worked out
    -- again first (SOLAR-790; the rest by the hourly job)
    perform private.holds_refresh(x.plant_id)
       from (select distinct r.plant_id from unnest(rd) r order by 1) x
      -- the inverters in this save only: a replaced one that never reports again refreshes nothing
      where exists (select 1 from unnest(rd) i
                     where i.plant_id = x.plant_id
                       and not exists (select 1 from plants.inverter_holds h
                                        where h.plant_id = x.plant_id and h.sn = i.sn
                                          and h.at > now() - case when h.live_n >= 50 then interval '2 hours' else interval '10 minutes' end));
  exception when others then
    raise warning 'holds_refresh failed: %', sqlerrm;
  end;
  -- each plant's blocks on their own. A plant another build holds is skipped, not waited for (the
  -- next minute's save builds from 30 min back), so the save never runs out of time on it
  for a in select r.plant_id, min(r.ts - 1800) as lo, max(r.ts) + 1 as hi
             -- from 30 min back: an upload is timed by its device time up to 30 min before the read
             -- (blocks_build), so a late one lands in a block that far back
             from unnest(rd) r group by r.plant_id order by r.plant_id loop
    if not pg_try_advisory_xact_lock(hashtext('plants.blocks'), hashtext(a.plant_id::text)) then
      raise warning 'blocks_build % skipped: another build holds it', a.plant_id;
      continue;
    end if;
    begin
      perform plants.blocks_build(a.plant_id, a.lo, a.hi);
    exception when others then
      raise warning 'blocks_build % failed: %', a.plant_id, sqlerrm;
    end;
  end loop;

  return jsonb_build_object(
    'readings', n_readings,
    'strings',  n_strings,
    'plants',   to_jsonb(plant_list),
    'gaps',     to_jsonb(gaps));
end;
$function$;

commit;
