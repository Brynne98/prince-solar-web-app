-- SOLAR-811: the plant feed's minutes count beside the inverters' own blocks, for the seconds no
-- inverter of the plant covers (a rest block: sn = '', rest), instead of one or the other. Readers add
-- a rest block to the inverter blocks; a block stored summed before (not rest) still stands alone.

alter table plants.inverter_5m add column if not exists rest boolean not null default false;

-- a new column out: drop first (no other function's body is bound to it)
drop function if exists plants.block_rows(bigint, bigint, bigint);

CREATE OR REPLACE FUNCTION plants.block_rows(p_plant bigint, p_from bigint, p_to bigint)
 RETURNS TABLE(ts bigint, sn text, covered_s smallint, pv_wh real, load_wh real, chg_wh real, dis_wh real, live_s smallint, soc_last real, rest boolean)
 LANGUAGE sql
 STABLE
AS $function$
  -- SOLAR-790: the one read of a plant's inverter blocks that start in [p_from, p_to), as every figure
  -- counts them. A block of history stored summed (sn = '', not rest) stands for the plant's whole 5
  -- minutes while it is there; the inverters' own blocks at that time wait (plants.blocks_build drops the
  -- summed block once every inverter covers as much). A rest block (sn = '', rest: the plant feed's
  -- seconds no inverter covered, SOLAR-811) is added to them. Battery in (chg) and out (dis): an
  -- inverter's block by the plant's sign setting; a summed block is stored "+ = charging" whatever the
  -- setting. live_s: the seconds read live (the rest the brand's history); soc_last: the block's last charge.
  -- No search_path and no security definer, so the callers' queries take it in
  select b.ts, b.sn, b.covered_s, b.pv_wh, b.load_wh,
         case when b.sn <> '' and o.pos_out then b.batt_neg_wh else b.batt_pos_wh end,
         case when b.sn <> '' and o.pos_out then b.batt_pos_wh else b.batt_neg_wh end,
         b.live_s, b.soc_last, b.rest
    from plants.inverter_5m b,
         (select coalesce((select s.batt_positive_means from plants.settings s where s.plant_id = p_plant), 'discharging') = 'discharging' as pos_out) o
   where b.plant_id = p_plant and b.ts >= p_from and b.ts < p_to
     and (b.sn = '' or not exists (select 1 from plants.inverter_5m x where x.plant_id = p_plant and x.ts = b.ts and x.sn = '' and not x.rest))
$function$;

CREATE OR REPLACE FUNCTION plants.blocks_build(p_plant bigint, p_from bigint, p_to bigint)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
 SET lock_timeout TO '2s'
 SET plan_cache_mode TO 'force_custom_plan'
AS $function$
-- SOLAR-790: every 5-minute block a reading in [p_from, p_to) touches, recomputed from the raw
-- readings. Returns the inverter blocks written. A block row held by another build fails it in 2 s
-- (a lock error the caller catches; a statement cancel would take the poll's minute with it).
-- Planned on each call: a cached generic plan misjudges the window and ran a 2-day rebuild 3x slower.
declare
  maxcap constant int := 1800;              -- the longest any reading may be held
  nw bigint := extract(epoch from now())::bigint;
  a bigint := p_from - p_from % 300;
  -- holds reach forward; time not yet come is not known
  b bigint := least((p_to + maxcap) - (p_to + maxcap) % 300 + 300, extract(epoch from clock_timestamp())::bigint);
  -- raw readings are complete from here on (kept ~8 days): a rebuild there is the truth; before it a
  -- rebuild may only add
  keep bigint := extract(epoch from now())::bigint - 7 * 86400;
  tz text := plants.tz(p_plant);
  nogrid boolean := coalesce((select s.features_source = 'user' and s.has_grid = false
                                from plants.settings s where s.plant_id = p_plant), false);
  -- the inverters' battery: + is discharging unless the plant's setting says charging (plants.block_rows)
  pos_out boolean := coalesce((select s.batt_positive_means from plants.settings s where s.plant_id = p_plant), 'discharging') = 'discharging';
  n int;
begin
  if p_from is null or p_to is null or p_to <= p_from or b <= a then return 0; end if;
  -- one build of a plant at a time: a build reading before another's commit would write (or drop)
  -- blocks from the older readings
  perform pg_advisory_xact_lock(hashtext('plants.blocks'), hashtext(p_plant::text));
  -- the clock as of the lock: a transaction that waited for another's build must not cut its blocks
  -- at its own older start
  b := least((p_to + maxcap) - (p_to + maxcap) % 300 + 300, extract(epoch from clock_timestamp())::bigint);
  keep := extract(epoch from clock_timestamp())::bigint - 7 * 86400;

  -- the plant's inverters per block (the one rule)
  with mem as materialized (select x.blk, x.sn from plants.block_inverters(p_plant, a, b) x),
  inv as (select distinct mem.sn from mem),
  -- the strings' inverters too, for their hold (not counted as the plant's inverters)
  -- and an upload read late (after b) for a sample before it
  cap_sn as (select sn from inv union select st.sn from public.strings st where st.plant_id = p_plant and st.ts >= a - 2 * maxcap and st.ts < b + maxcap
             union select r.sn from public.readings r where r.plant_id = p_plant and r.ts >= a - 2 * maxcap and r.ts < b + maxcap),
  cap as (
    -- a reading holds to the next one, at most its inverter's usual upload gap (SOLAR-785, one rule
    -- for live readings and history samples, as of the window's end: private.hold_s)
    select i.sn, least(coalesce(u.hold_s, 360), maxcap) as lc, least(coalesce(h.hold_s, 360), maxcap) as hc
      from cap_sn i left join private.hold_s(p_plant, b, 'live') u on u.sn = i.sn
      left join private.hold_s(p_plant, b, 'history') h on h.sn = i.sn
  ),
  lrun as (
    -- each read, with its upload's time (device time, in the plant's zone) and its run: rows in a
    -- row with one upload time (carried and held minutes) are one upload. A device time that does
    -- not parse does not date the read
    select z.*, sum(z.chg) over (partition by z.sn order by z.ts rows unbounded preceding) as run
      from (select r.*,
                   case when r.device_time is null or r.device_time is distinct from lag(r.device_time) over (partition by r.sn order by r.ts)
                        then 1 else 0 end as chg,
                   extract(epoch from (private.device_ts(r.device_time) at time zone tz))::bigint as dev
              from public.readings r
             -- reads up to half an hour past b still date samples before it (an upload read late)
             where r.plant_id = p_plant and r.ts >= a - 2 * maxcap and r.ts < b + maxcap) z
  ),
  lr as (
    -- one sample per upload: a settled read before a held one (a held read repeats the last
    -- balanced watts), then the first. Its time is the upload's when that is no more than 30 min
    -- before the run's first read and no later than a minute after it (else a wrong clock: the read's)
    select distinct on (y.sn, y.run) y.*,
           case when y.dev between y.t0 - 1800 and y.t0 + 60 then y.dev else y.t0 end as s
      from (select lrun.*, min(lrun.ts) over (partition by lrun.sn, lrun.run) as t0 from lrun) y
     order by y.sn, y.run, (y.held is not null), y.ts
  ),
  lr1 as (
    -- one sample per moment: two uploads dated the same second keep one, a settled read before a
    -- held one, then the later read, so each sample has one next one
    select distinct on (lr.sn, lr.s) lr.* from lr order by lr.sn, lr.s, (lr.held is not null), lr.ts desc
  ),
  live as (
    select x.* from (
      select lr.sn, lr.s, least(coalesce(lead(lr.s) over (partition by lr.sn order by lr.s), b), lr.s + c.lc, b) as e, true as live,
             lr.pv_w::real as pv, lr.load_w::real as load, lr.grid_w::real as grid, lr.batt_power_w::real as batt,
             nullif(lr.batt_soc, 0)::real as soc, nullif(lr.batt_voltage_v, 0)::real as batt_v,
             plants.batt_temp(lr.batt_temp_c)::real as batt_c,
             lr.grid_volt_v::real as grid_v,
             nullif(lr.grid_freq_hz, 0)::real as grid_hz, lr.output_volt_v::real as out_v, nullif(lr.output_freq_hz, 0)::real as out_hz,
             -- L1 over 100 V is On; a dated 0 V or a low voltage is Off; an undated 0 V does not vote
             case when lr.grid_volt_v is not null and (lr.grid_volt_v <> 0 or lr.device_time is not null)
                  then public.grid_live(lr.grid_volt_v) end as present
        from lr1 lr join cap c on c.sn = lr.sn) x
     where x.e > x.s
  ),
  hr as (
    -- the brand's history samples with power or a grid vote (temperature-only rows hold nothing)
    select h.*, lead(h.ts) over (partition by h.sn order by h.ts) as nx
      from public.inverter_history h
     where h.plant_id = p_plant and h.ts >= a - maxcap and h.ts < b
       and (h.pv_w is not null or h.load_w is not null or h.grid_w is not null or h.batt_w is not null
            or h.grid_v is not null or h.grid_fac_hz is not null)
  ),
  hist as (
    -- a history sample holds to the next one, at most its hold (a live reading holding the same moment
    -- is the better one: piece)
    select x.* from (
      select hr.sn, hr.ts as s, least(coalesce(hr.nx, b), hr.ts + c.hc, b) as e,
             false as live,
             hr.pv_w as pv, hr.load_w as load, hr.grid_w as grid, hr.batt_w as batt, nullif(hr.soc, 0) as soc,
             nullif(hr.batt_v, 0) as batt_v, plants.batt_temp(hr.batt_c) as batt_c,
             hr.grid_v, nullif(hr.grid_fac_hz, 0) as grid_hz,
             hr.vac_v as out_v, nullif(hr.fac_hz, 0) as out_hz,
             -- grid volts when the brand has them, else 40 Hz or more is On; an owner with no grid:
             -- the frequency is the inverter's own
             case when nogrid then null when hr.grid_v is not null then public.grid_live(hr.grid_v)
                  when hr.grid_fac_hz is not null then hr.grid_fac_hz >= 40 end as present
        from hr join cap c on c.sn = hr.sn) x
     where x.e > x.s
  ),
  iv as (select * from live union all select * from hist),
  -- the plant's inverters (their spans: an upload read late is dated into its span by
  -- plants.spans_on_readings); one outside them builds nothing (SOLAR-812)
  invx as (select sn from inv),
  n_inv as (select mem.blk, count(*) as cnt from mem group by mem.blk),
  bp as (
    -- every moment something changes: a reading starts or stops, a block starts
    select distinct t from (
      select greatest(iv.s, a) as t from iv where iv.e > a
      union all select least(iv.e, b) from iv where iv.e > a
      union all select g from generate_series(a, b, 300) g) z
     where t >= a and t <= b
  ),
  seg as (select t, lead(t) over (order by t) as t2 from bp),
  ev as (
    -- per inverter at each moment: the newest live reading started (with its end: live holds don't
    -- overlap, so the newest ends last) and the newest history sample started
    select z.sn, z.t, z.t2,
           max(z.s) filter (where z.live) over w as ls, max(z.e) filter (where z.live) over w as le,
           max(z.s) filter (where not z.live) over w as hs
      from (select i.sn, sg.t, sg.t2, null::bigint as s, null::bigint as e, null::boolean as live, 1 as k
              from invx i cross join seg sg where sg.t2 is not null
            union all
            select iv.sn, iv.s, null, iv.s, iv.e, iv.live, 0 from iv) z
    window w as (partition by z.sn order by z.t, z.k rows unbounded preceding)
  ),
  -- only while the inverter is one of the plant's (SOLAR-812: a stale upload of one back after
  -- days adds no watts and casts no grid vote). Cut here, on its own: as a filter on piece the
  -- planner joined every reading to every block of its inverter first (6 M rows sorted on disk,
  -- 55 s of a 2-day rebuild of a 3-inverter plant, SOLAR-829)
  evm as materialized (
    select ev.* from ev join mem on mem.sn = ev.sn and mem.blk = ev.t - ev.t % 300 where ev.t2 is not null
  ),
  piece as materialized (
    select ev.sn, ev.t, (ev.t2 - ev.t)::int as dur, iv.s, iv.live, iv.pv, iv.load, iv.grid, iv.batt, iv.soc,
           iv.batt_v, iv.batt_c, iv.grid_v, iv.grid_hz, iv.out_v, iv.out_hz, iv.present,
           (iv.pv is not null or iv.load is not null or iv.grid is not null or iv.batt is not null) as powered
      -- the live reading while its hold lasts, else the history sample while its hold lasts: history
      -- under a live hold starts where it ends and goes on after a short one
      from evm ev join iv on iv.sn = ev.sn and iv.live = coalesce(ev.le > ev.t, false)
                     and iv.s = case when ev.le > ev.t then ev.ls else ev.hs end
     where ev.t < iv.e
  ),
  temps as (
    -- the brand's temperatures and output side, as sampled (not held)
    select h.sn, h.ts - h.ts % 300 as blk, max(h.ac_c) as ac_c_max, min(h.dc_c) as dc_c_min, max(h.dc_c) as dc_c_max,
           min(h.vac_v) as out_v_min, max(h.vac_v) as out_v_max, min(nullif(h.fac_hz, 0)) as out_hz_min, max(nullif(h.fac_hz, 0)) as out_hz_max
      from public.inverter_history h
     where h.plant_id = p_plant and h.ts >= a and h.ts < b
       and (h.ac_c is not null or h.dc_c is not null or h.vac_v is not null or h.fac_hz is not null)
     group by h.sn, h.ts - h.ts % 300
  ),
  k as (
    select p.sn, p.t - p.t % 300 as blk,
           coalesce(sum(p.dur) filter (where p.powered), 0)::smallint as covered_s,
           coalesce(sum(p.dur) filter (where p.powered and p.live), 0)::smallint as live_s,
           (sum(greatest(p.pv, 0) * p.dur) filter (where p.pv is not null) / 3600)::real as pv_wh,
           (sum(greatest(p.load, 0) * p.dur) filter (where p.load is not null) / 3600)::real as load_wh,
           (sum(greatest(p.grid, 0) * p.dur) filter (where p.grid is not null) / 3600)::real as grid_pos_wh,
           (sum(greatest(-p.grid, 0) * p.dur) filter (where p.grid is not null) / 3600)::real as grid_neg_wh,
           (sum(greatest(p.batt, 0) * p.dur) filter (where p.batt is not null) / 3600)::real as batt_pos_wh,
           (sum(greatest(-p.batt, 0) * p.dur) filter (where p.batt is not null) / 3600)::real as batt_neg_wh,
           (array_agg(p.soc order by p.t desc) filter (where p.soc is not null))[1] as soc_last,
           (sum(p.batt_v * p.dur) / nullif(sum(p.dur) filter (where p.batt_v is not null), 0))::real as batt_v_avg,
           max(p.batt_c) as batt_c_max,
           (sum(p.grid_v * p.dur) / nullif(sum(p.dur) filter (where p.grid_v is not null), 0))::real as grid_v_avg,
           min(p.grid_v) as grid_v_min, max(p.grid_v) as grid_v_max,
           min(p.grid_hz) as grid_hz_min, max(p.grid_hz) as grid_hz_max,
           min(p.out_v) filter (where p.live) as out_v_min, max(p.out_v) filter (where p.live) as out_v_max,
           min(p.out_hz) filter (where p.live) as out_hz_min, max(p.out_hz) filter (where p.live) as out_hz_max,
           coalesce(sum(p.dur) filter (where p.present is not null), 0)::smallint as voted_s,
           coalesce(sum(p.dur) filter (where not p.present), 0)::smallint as grid_off_s,
           (min(p.t) filter (where not p.present) - (p.t - p.t % 300))::smallint as off_from,
           (max(p.t + p.dur) filter (where not p.present) - (p.t - p.t % 300))::smallint as off_to
      from piece p
     group by p.sn, p.t - p.t % 300
  ),
  fm as (
    select x.ts, x.ts - x.ts % 300 as blk, x.pv_w, x.load_w, x.grid_w, x.batt_w, x.soc
      from public.agg_minute x
     where x.plant_id = p_plant and x.source = 'plantfeed' and x.ts >= a and x.ts < b
       and (x.pv_w is not null or x.load_w is not null or x.grid_w is not null or x.batt_w is not null)
  ),
  -- a block before the raw readings' days whose inverters this build would not write again (it sees
  -- less of one, or as much with fewer seconds live: plants.inverter_5m's upsert below keeps the stored)
  short as (
    select mem.blk from mem
      join plants.inverter_5m s on s.plant_id = p_plant and s.ts = mem.blk and s.sn = mem.sn
      left join k on k.blk = mem.blk and k.sn = mem.sn
     where mem.blk < keep
       and not (coalesce(k.covered_s, 0) > s.covered_s or (coalesce(k.covered_s, 0) = s.covered_s and coalesce(k.live_s, 0) >= s.live_s))
  ),
  -- (SOLAR-811) a rest block before the raw readings' days this build cannot make again (a block seen
  -- short, or its feed minutes gone): it, its inverters' blocks and its grid stay as they are, or an
  -- inverter's history coming in later would count with the share the rest already holds
  frozen as (
    select o.ts from plants.inverter_5m o
     where o.plant_id = p_plant and o.sn = '' and o.rest and o.ts >= a and o.ts < b and o.ts < keep
       and (o.ts in (select short.blk from short) or o.ts not in (select fm.blk from fm))
  ),
  ins as (
    insert into plants.inverter_5m as o (plant_id, ts, sn, covered_s, live_s, pv_wh, load_wh, grid_pos_wh, grid_neg_wh,
      batt_pos_wh, batt_neg_wh, soc_last, batt_v_avg, batt_c_max,
      grid_v_avg, grid_v_min, grid_v_max, grid_hz_min, grid_hz_max,
      out_v_min, out_v_max, out_hz_min, out_hz_max, ac_c_max, dc_c_min, dc_c_max, voted_s, grid_off_s, off_from, off_to,
      pv_total, load_total, grid_in_total, grid_out_total, batt_chg_total, batt_dis_total, built_at)
    select p_plant, coalesce(k.blk, tp.blk), coalesce(k.sn, tp.sn), coalesce(k.covered_s, 0), coalesce(k.live_s, 0),
           k.pv_wh, k.load_wh, k.grid_pos_wh, k.grid_neg_wh,
           k.batt_pos_wh, k.batt_neg_wh, k.soc_last, k.batt_v_avg, k.batt_c_max,
           k.grid_v_avg, k.grid_v_min, k.grid_v_max, k.grid_hz_min, k.grid_hz_max,
           least(k.out_v_min, tp.out_v_min), greatest(k.out_v_max, tp.out_v_max),
           least(k.out_hz_min, tp.out_hz_min), greatest(k.out_hz_max, tp.out_hz_max),
           tp.ac_c_max, tp.dc_c_min, tp.dc_c_max,
           coalesce(k.voted_s, 0), coalesce(k.grid_off_s, 0), k.off_from, k.off_to,
           c.pv_total_kwh, c.load_total_kwh, c.grid_import_total_kwh, c.grid_export_total_kwh, c.batt_chg_total_kwh, c.batt_dischg_total_kwh,
           now()
      from k full join temps tp on tp.sn = k.sn and tp.blk = k.blk
      left join lateral (
        -- the counters of the block's last live reading
        select r.* from public.readings r
         where r.plant_id = p_plant and r.sn = coalesce(k.sn, tp.sn)
           and r.ts >= coalesce(k.blk, tp.blk) and r.ts < coalesce(k.blk, tp.blk) + 300
         order by r.ts desc limit 1) c on true
     where coalesce(k.blk, tp.blk) >= a
       and coalesce(k.blk, tp.blk) not in (select frozen.ts from frozen)
     order by 2, 3
    on conflict (plant_id, ts, sn) do update set
      covered_s = excluded.covered_s, live_s = excluded.live_s, pv_wh = excluded.pv_wh, load_wh = excluded.load_wh,
      grid_pos_wh = excluded.grid_pos_wh, grid_neg_wh = excluded.grid_neg_wh, batt_pos_wh = excluded.batt_pos_wh,
      batt_neg_wh = excluded.batt_neg_wh, soc_last = excluded.soc_last, batt_v_avg = excluded.batt_v_avg,
      batt_c_max = excluded.batt_c_max, grid_v_avg = excluded.grid_v_avg,
      grid_v_min = excluded.grid_v_min, grid_v_max = excluded.grid_v_max,
      grid_hz_min = excluded.grid_hz_min, grid_hz_max = excluded.grid_hz_max, out_v_min = excluded.out_v_min,
      out_v_max = excluded.out_v_max, out_hz_min = excluded.out_hz_min, out_hz_max = excluded.out_hz_max,
      ac_c_max = coalesce(excluded.ac_c_max, o.ac_c_max), dc_c_min = coalesce(excluded.dc_c_min, o.dc_c_min),
      dc_c_max = coalesce(excluded.dc_c_max, o.dc_c_max),
      voted_s = excluded.voted_s, grid_off_s = excluded.grid_off_s, off_from = excluded.off_from, off_to = excluded.off_to,
      pv_total = coalesce(excluded.pv_total, o.pv_total), load_total = coalesce(excluded.load_total, o.load_total),
      grid_in_total = coalesce(excluded.grid_in_total, o.grid_in_total), grid_out_total = coalesce(excluded.grid_out_total, o.grid_out_total),
      batt_chg_total = coalesce(excluded.batt_chg_total, o.batt_chg_total), batt_dis_total = coalesce(excluded.batt_dis_total, o.batt_dis_total),
      built_at = excluded.built_at
     -- raw readings complete: the rebuild is the truth; older: only more seconds, or as many with
     -- as many of them live
     where o.ts >= keep or excluded.covered_s > o.covered_s
        or (excluded.covered_s = o.covered_s and excluded.live_s >= o.live_s)
    returning 1
  ),
  -- inside the raw readings' days a block the rebuild left empty goes (rows apart from the upserts')
  idel as (
    delete from plants.inverter_5m o
     where o.plant_id = p_plant and o.ts >= a and o.ts < b and o.ts >= keep and o.sn <> ''
       and not exists (select 1 from k where k.sn = o.sn and k.blk = o.ts)
       and not exists (select 1 from temps tp where tp.sn = o.sn and tp.blk = o.ts)
  ),
  m as (
    -- the plant at each moment: every one of its inverters then (mem) known, or the moment does not
    -- count; its sums are of those inverters only (one outside them, a stale upload, adds nothing:
    -- Neon re-check 10). The grid vote is the newest evidence's: an inverter whose reading started
    -- over a minute before another's newest does not vote
    select p.t, min(p.dur) as dur, sum(p.grid) filter (where p.member) as grid, sum(p.pv) filter (where p.member) as pv,
           sum(p.load) filter (where p.member) as load,
           -- (a moment with none of the plant's inverters is not complete)
           coalesce(count(p.pv) filter (where p.member) = max(c.cnt), false) as pv_in,
           coalesce(count(p.load) filter (where p.member) = max(c.cnt), false) as load_in,
           coalesce(count(p.grid) filter (where p.member) = max(c.cnt), false) as all_in,
           -- (SOLAR-811: every inverter of the plant read at the moment: the plant feed's minute adds nothing
           -- there; else it adds what the ones read do not: the feed less their sum)
           coalesce(count(*) filter (where p.member and p.powered) = max(c.cnt), false) as full_in,
           coalesce(bool_or(p.member and p.powered), false) as any_in,
           sum(case when pos_out then -p.batt else p.batt end) filter (where p.member) as batt_chg,
           bool_or(p.present) filter (where p.present is not null and p.s >= p.newest - 60) as present
      from (select q.*, max(q.s) filter (where q.present is not null) over (partition by q.t) as newest,
                   mb.sn is not null as member
              from piece q left join mem mb on mb.blk = q.t - q.t % 300 and mb.sn = q.sn) p
      left join n_inv c on c.blk = p.t - p.t % 300
     group by p.t
  ),
  -- SOLAR-811: the plant feed's minutes (the brand's plant sums, public.agg_minute 'plantfeed') count
  -- where not every inverter of the plant read (a reading's hold into the gap counts as read): a rest
  -- block (sn = '', rest) the readers add to the inverters' own. At a moment some inverters read, it
  -- holds the feed less their sum (the others' share); where none read, the feed; each moment's in and
  -- out apart. Its covered seconds: those no inverter read (time beside the inverters'). Its grid: the
  -- feed's where the plant's grid is not known from every inverter (plants.plant_5m counts only moments
  -- every inverter knows it). Battery "+ = charging"
  -- the moments of the blocks with feed minutes only (a moment never crosses a block's start)
  mf as materialized (
    select x.*, x.t - x.t % 300 as blk from m x where x.t - x.t % 300 in (select fm.blk from fm)
  ),
  fms as (
    -- each feed minute against the moments in it: the seconds of each, and what the feed adds there
    select f.ts, f.blk, f.pv_w, f.load_w, f.grid_w, f.batt_w, f.soc, x.full_in, x.any_in, x.all_in,
           -- (greatest and least skip a null: a minute with no moment has none)
           case when x.t is null then 0 else greatest(0, least(x.t + x.dur, f.ts + 60) - greatest(x.t, f.ts)) end as ov,
           greatest(f.pv_w - coalesce(x.pv, 0), 0) as d_pv, greatest(f.load_w - coalesce(x.load, 0), 0) as d_load,
           f.batt_w - coalesce(x.batt_chg, 0) as d_batt
      from fm f left join mf x on x.blk = f.blk and x.t < f.ts + 60 and x.t + x.dur > f.ts
  ),
  fmc as (
    -- per feed minute: its seconds not every inverter read (free_s), none read (none_s), the grid not
    -- known (gfree_s), and the watt-seconds the feed adds: at the moments not every inverter read, and
    -- the feed's own for the seconds with no moment at all (60 - cov)
    select f.ts, f.blk, f.pv_w, f.load_w, f.grid_w, f.batt_w, f.soc,
           sum(f.ov) filter (where f.full_in) as full_s, sum(f.ov) as cov,
           sum(f.ov) filter (where not f.any_in) as nobody_s,
           sum(f.ov) filter (where f.all_in) as grid_s,
           sum(f.ov * f.d_pv) filter (where not f.full_in) as a_pv, sum(f.ov * f.d_load) filter (where not f.full_in) as a_load,
           sum(f.ov * greatest(f.d_batt, 0)) filter (where not f.full_in) as a_chg,
           sum(f.ov * greatest(-f.d_batt, 0)) filter (where not f.full_in) as a_dis
      from fms f
     group by f.ts, f.blk, f.pv_w, f.load_w, f.grid_w, f.batt_w, f.soc
  ),
  fmw as (
    select f.ts, f.blk, f.pv_w, f.load_w, f.grid_w, f.batt_w, f.soc,
           60 - coalesce(f.full_s, 0) as free_s,
           (60 - coalesce(f.cov, 0)) + coalesce(f.nobody_s, 0) as none_s,
           60 - coalesce(f.grid_s, 0) as gfree_s,
           coalesce(f.a_pv, 0) + greatest(f.pv_w, 0) * (60 - coalesce(f.cov, 0)) as pv_ws,
           coalesce(f.a_load, 0) + greatest(f.load_w, 0) * (60 - coalesce(f.cov, 0)) as load_ws,
           coalesce(f.a_chg, 0) + greatest(f.batt_w, 0) * (60 - coalesce(f.cov, 0)) as chg_ws,
           coalesce(f.a_dis, 0) + greatest(-f.batt_w, 0) * (60 - coalesce(f.cov, 0)) as dis_ws
      from fmc f
  ),
  rest as (
    select f.blk, sum(f.none_s)::smallint as covered_s, sum(f.free_s) as free_s,
           -- (a minute every inverter read adds no figure, not a 0: unknown stays unknown)
           (sum(f.pv_ws) filter (where f.pv_w is not null and f.free_s > 0) / 3600)::real as pv_wh,
           (sum(f.load_ws) filter (where f.load_w is not null and f.free_s > 0) / 3600)::real as load_wh,
           (sum(greatest(f.grid_w, 0) * f.gfree_s) filter (where f.grid_w is not null) / 3600)::real as grid_pos_wh,
           (sum(greatest(-f.grid_w, 0) * f.gfree_s) filter (where f.grid_w is not null) / 3600)::real as grid_neg_wh,
           (sum(f.chg_ws) filter (where f.batt_w is not null and f.free_s > 0) / 3600)::real as batt_pos_wh,
           (sum(f.dis_ws) filter (where f.batt_w is not null and f.free_s > 0) / 3600)::real as batt_neg_wh,
           (array_agg(f.soc order by f.ts desc) filter (where f.soc is not null and f.free_s > 0))[1]::real as soc_last,
           coalesce(sum(f.gfree_s) filter (where f.grid_w is not null), 0)::smallint as gcov,
           -- the block's seconds every inverter read, and those the plant's grid is known
           coalesce((select sum(x.dur) filter (where x.full_in) from mf x where x.t - x.t % 300 = f.blk), 0) as inv_s,
           coalesce((select sum(x.dur) filter (where x.all_in) from mf x where x.t - x.t % 300 = f.blk), 0) as grid_s
      from fmw f
     where f.blk >= a and f.blk not in (select short.blk from short) and f.blk not in (select frozen.ts from frozen)
     group by f.blk
  ),
  -- the rest blocks written: a block stored summed before (converted, or the feed's minutes before
  -- SOLAR-811) becomes one only when the plant is known as long (every inverter read, or the feed), its
  -- grid too
  conv as (
    select r.* from rest r
      left join plants.inverter_5m o on o.plant_id = p_plant and o.ts = r.blk and o.sn = ''
      left join plants.plant_5m g on g.plant_id = p_plant and g.ts = r.blk
     where r.free_s > 0
       and (o.ts is null or o.rest
            or (r.free_s + r.inv_s >= o.covered_s and r.gcov + r.grid_s >= coalesce(g.covered_s, 0)))
  ),
  rins as (
    insert into plants.inverter_5m as o (plant_id, ts, sn, rest, covered_s, live_s, pv_wh, load_wh, grid_pos_wh, grid_neg_wh,
                                         batt_pos_wh, batt_neg_wh, soc_last, voted_s, grid_off_s, built_at)
    select p_plant, c.blk, '', true, c.covered_s, 0, c.pv_wh, c.load_wh, c.grid_pos_wh, c.grid_neg_wh,
           c.batt_pos_wh, c.batt_neg_wh, c.soc_last, 0, 0, now()
      from conv c
     order by 2
    on conflict (plant_id, ts, sn) do update set
      rest = true, covered_s = excluded.covered_s, live_s = 0, pv_wh = excluded.pv_wh, load_wh = excluded.load_wh,
      grid_pos_wh = excluded.grid_pos_wh, grid_neg_wh = excluded.grid_neg_wh, batt_pos_wh = excluded.batt_pos_wh,
      batt_neg_wh = excluded.batt_neg_wh, soc_last = excluded.soc_last, built_at = excluded.built_at
  ),
  -- a block before the raw readings' days this build sees short, with no rest block: the feed's minutes
  -- there are stored as before SOLAR-811 (the stored blocks can't be split by moment). Their energy as a
  -- summed block standing alone, where not every inverter's stored block covers as many of the minutes
  -- with power, or a summed block there would not give way (bdel) and covers no more; their grid where the
  -- plant's stored grid and this build's own are shorter (this build's own, longer than both, is written)
  ofm as (
    select f.blk, least(count(*) filter (where f.pv_w is not null or f.load_w is not null or f.batt_w is not null), 5) * 60 as cov,
           least(count(f.grid_w), 5) * 60 as gcov,
           sum(f.pv_w) / 60.0 as pv, sum(f.load_w) / 60.0 as load,
           sum(greatest(f.grid_w, 0)) / 60.0 as gpos, sum(greatest(-f.grid_w, 0)) / 60.0 as gneg,
           sum(greatest(f.batt_w, 0)) / 60.0 as bpos, sum(greatest(-f.batt_w, 0)) / 60.0 as bneg,
           (array_agg(f.soc order by f.ts desc) filter (where f.soc is not null))[1] as soc,
           (select x.covered_s from plants.inverter_5m x where x.plant_id = p_plant and x.ts = f.blk and x.sn = '') as sum_s,
           coalesce((select g.covered_s from plants.plant_5m g where g.plant_id = p_plant and g.ts = f.blk), 0) as grid_s,
           coalesce((select sum(x.dur) filter (where x.all_in) from mf x where x.blk = f.blk), 0) as own_g
      from fm f
     where f.blk >= a and f.blk in (select short.blk from short)
       and not exists (select 1 from plants.inverter_5m o where o.plant_id = p_plant and o.ts = f.blk and o.sn = '' and o.rest)
     group by f.blk
  ),
  -- a summed block (sn = '', not rest) that gives way to the inverters' own: every inverter covers as
  -- much of it, and the plant's grid is known as long as its grid (SOLAR-790)
  gives as (
    select o.ts from plants.inverter_5m o
     where o.plant_id = p_plant and o.sn = '' and not o.rest and o.ts >= a and o.ts < b
       and (select count(*) from k join mem on mem.blk = k.blk and mem.sn = k.sn where k.blk = o.ts and k.covered_s >= o.covered_s)
           >= greatest((select c.cnt from n_inv c where c.blk = o.ts), 1)
       -- the grid as long as the summed block's own (its row in plants.plant_5m; none, an off-grid plant: 0)
       and coalesce((select sum(m.dur) filter (where m.all_in) from m where m.t - m.t % 300 = o.ts), 0)
           >= coalesce((select g.covered_s from plants.plant_5m g where g.plant_id = p_plant and g.ts = o.ts), 0)
  ),
  osum as (
    select o.* from ofm o
     where o.cov > 0 and coalesce(o.sum_s, 0) <= o.cov
       -- (a summed row there that would not give way at the refill's length: every inverter covering as much)
       and ((o.sum_s is not null
             and (o.blk not in (select gives.ts from gives)
                  or (select count(*) from k join mem on mem.blk = k.blk and mem.sn = k.sn where k.blk = o.blk and k.covered_s >= o.cov)
                     < greatest((select c.cnt from n_inv c where c.blk = o.blk), 1)))
            or exists (select 1 from mem left join plants.inverter_5m s on s.plant_id = p_plant and s.ts = mem.blk and s.sn = mem.sn
                        where mem.blk = o.blk and coalesce(s.covered_s, 0) < o.cov))
  ),
  ogrid as (
    -- (where this build's own grid there, every inverter known, is shorter too: else it writes it)
    select o.* from ofm o where o.gcov > o.grid_s and o.gcov > o.own_g
  ),
  oins as (
    insert into plants.inverter_5m (plant_id, ts, sn, covered_s, live_s, pv_wh, load_wh, grid_pos_wh, grid_neg_wh,
                                    batt_pos_wh, batt_neg_wh, soc_last, voted_s, grid_off_s)
    select p_plant, o.blk, '', o.cov, 0, o.pv, o.load, o.gpos, o.gneg, o.bpos, o.bneg, o.soc, 0, 0 from osum o order by 2
    on conflict (plant_id, ts, sn) do update set
      covered_s = excluded.covered_s, pv_wh = excluded.pv_wh, load_wh = excluded.load_wh, grid_pos_wh = excluded.grid_pos_wh,
      grid_neg_wh = excluded.grid_neg_wh, batt_pos_wh = excluded.batt_pos_wh, batt_neg_wh = excluded.batt_neg_wh,
      soc_last = excluded.soc_last, built_at = now()
  ),
  opins as (
    insert into plants.plant_5m as g (plant_id, ts, covered_s, bought_wh, sold_wh, voted_s, grid_off_s)
    select p_plant, o.blk, o.gcov, o.gpos, o.gneg, 0, 0 from ogrid o order by 2
    on conflict (plant_id, ts) do update set covered_s = excluded.covered_s, bought_wh = excluded.bought_wh, sold_wh = excluded.sold_wh
  ),
  -- a rest block with nothing left (the inverters cover the feed's minutes now): gone, where this
  -- build sees the feed's minutes or the raw readings are complete
  rdel as (
    delete from plants.inverter_5m o
     where o.plant_id = p_plant and o.sn = '' and o.rest and o.ts >= a and o.ts < b
       and o.ts not in (select c.blk from conv c)
       and (o.ts >= keep or o.ts in (select r.blk from rest r))
  ),
  -- a block of history stored summed (sn = '': converted, or the plant feed's minutes before SOLAR-811)
  -- gives way to the inverters' own once every inverter covers as much of it, and the plant's grid is
  -- known as long as its grid (SOLAR-790); until then it stands for the plant's 5 minutes
  -- (plants.block_rows), its grid too (held)
  bdel as (
    delete from plants.inverter_5m o
     where o.plant_id = p_plant and o.sn = '' and not o.rest and o.ts >= a and o.ts < b
       and o.ts not in (select c.blk from conv c) and o.ts not in (select osum.blk from osum)
       and o.ts in (select gives.ts from gives)
    returning o.ts
  ),
  held as (
    select o.ts from plants.inverter_5m o where o.plant_id = p_plant and o.sn = '' and not o.rest and o.ts >= a and o.ts < b
    except select ts from bdel except select c.blk from conv c
    union select frozen.ts from frozen union select osum.blk from osum union select ogrid.blk from ogrid
    -- (a block before the raw readings' days whose own grid this build knows longer than the stored and the feed's)
    except select o.blk from ofm o where o.own_g > o.grid_s and o.own_g >= o.gcov
  ),
  -- the plant's grid per block: the moments every inverter knows it, and the feed's minutes for the rest
  mb as (
    select m.t - m.t % 300 as blk,
           coalesce(sum(m.dur) filter (where m.all_in), 0) as covered_s,
           sum(greatest(m.grid, 0) * m.dur) filter (where m.all_in) / 3600 as bought_wh,
           sum(greatest(-m.grid, 0) * m.dur) filter (where m.all_in) / 3600 as sold_wh,
           coalesce(sum(m.dur) filter (where m.present is not null), 0) as voted_s,
           -- one inverter On is On
           coalesce(sum(m.dur) filter (where not m.present), 0) as grid_off_s,
           min(m.t) filter (where not m.present) - (m.t - m.t % 300) as off_from,
           max(m.t + m.dur) filter (where not m.present) - (m.t - m.t % 300) as off_to,
           -- the peaks: the highest moment with every inverter known, its first second
           max(m.pv) filter (where m.pv_in) as pv_max_w, (array_agg(m.t order by m.pv desc, m.t) filter (where m.pv_in))[1] - (m.t - m.t % 300) as pv_max_s,
           max(m.load) filter (where m.load_in) as load_max_w, (array_agg(m.t order by m.load desc, m.t) filter (where m.load_in))[1] - (m.t - m.t % 300) as load_max_s,
           max(m.grid) filter (where m.all_in) as grid_max_w, (array_agg(m.t order by m.grid desc, m.t) filter (where m.all_in))[1] - (m.t - m.t % 300) as grid_max_s
      from m
     group by m.t - m.t % 300
  ),
  rg as (select r.blk, r.gcov, r.grid_pos_wh as gpos, r.grid_neg_wh as gneg from rest r where r.gcov > 0),
  pins as (
  insert into plants.plant_5m as o (plant_id, ts, covered_s, bought_wh, sold_wh, voted_s, grid_off_s, off_from, off_to,
                                    pv_max_w, pv_max_s, load_max_w, load_max_s, grid_max_w, grid_max_s)
  select p_plant, coalesce(x.blk, rg.blk),
         (coalesce(x.covered_s, 0) + coalesce(rg.gcov, 0))::smallint,
         (case when x.bought_wh is null and rg.gpos is null then null else coalesce(x.bought_wh, 0) + coalesce(rg.gpos, 0) end)::real,
         (case when x.sold_wh is null and rg.gneg is null then null else coalesce(x.sold_wh, 0) + coalesce(rg.gneg, 0) end)::real,
         coalesce(x.voted_s, 0)::smallint, coalesce(x.grid_off_s, 0)::smallint, x.off_from::smallint, x.off_to::smallint,
         x.pv_max_w, x.pv_max_s::smallint, x.load_max_w, x.load_max_s::smallint, x.grid_max_w, x.grid_max_s::smallint
    from mb x full join rg on rg.blk = x.blk
   where coalesce(x.blk, rg.blk) not in (select ts from held)
   order by 2
  on conflict (plant_id, ts) do update set
    covered_s = excluded.covered_s, bought_wh = excluded.bought_wh, sold_wh = excluded.sold_wh,
    voted_s = excluded.voted_s, grid_off_s = excluded.grid_off_s, off_from = excluded.off_from, off_to = excluded.off_to,
    pv_max_w = excluded.pv_max_w, pv_max_s = excluded.pv_max_s, load_max_w = excluded.load_max_w, load_max_s = excluded.load_max_s,
    grid_max_w = excluded.grid_max_w, grid_max_s = excluded.grid_max_s
   where o.ts >= keep or excluded.covered_s > o.covered_s
      or (excluded.covered_s = o.covered_s and excluded.voted_s >= o.voted_s)
      -- the grid of a summed block that gave way here, or became a rest block: the inverters' now (and the rest's)
      or o.ts in (select ts from bdel) or o.ts in (select c.blk from conv c)
  returning 1
  ),
  pdel as (
    delete from plants.plant_5m o
     where o.plant_id = p_plant and o.ts >= a and o.ts < b and o.ts >= keep
       and o.ts not in (select distinct m.t - m.t % 300 from m) and o.ts not in (select ts from held)
       and o.ts not in (select rg.blk from rg)
  ),
  xs0 as (
    -- strings: one sample per upload, its read's (or, with no read that minute, its own time)
    select distinct on (st.sn, st.no, coalesce(l.run, -st.ts)) st.sn, st.no, coalesce(l.s, st.ts) as ts, st.power_w, st.volt_v, st.today_kwh,
           (l.held is null) as settled, st.ts as rts
      from public.strings st
      left join (select lrun.sn, lrun.ts, lrun.run, lrun.held, lr.s from lrun join lr on lr.sn = lrun.sn and lr.run = lrun.run) l
        on l.sn = st.sn and l.ts = st.ts
     where st.plant_id = p_plant and st.ts >= a - 2 * maxcap and st.ts < b + maxcap
     order by st.sn, st.no, coalesce(l.run, -st.ts), (l.held is not null), st.ts
  ),
  xs as (
    -- each upload holds to the next of its string, at most its inverter's usual upload gap; two dated
    -- the same second: the settled, then the later read holds (the other holds nothing)
    select xs0.*, least(coalesce(lead(xs0.ts) over (partition by xs0.sn, xs0.no order by xs0.ts, xs0.settled, xs0.rts), b), xs0.ts + c.lc, b) as e
      from xs0 join cap c on c.sn = xs0.sn
  ),
  sg as (
    select g.blk, x.sn, x.no,
           sum(least(x.e, g.blk + 300) - greatest(x.ts, g.blk))::smallint as covered_s,
           (sum(greatest(x.power_w, 0) * (least(x.e, g.blk + 300) - greatest(x.ts, g.blk))) filter (where x.power_w is not null) / 3600)::real as wh,
           max(x.power_w)::real as max_w, ((array_agg(greatest(x.ts, g.blk) order by x.power_w desc nulls last, x.ts))[1] - g.blk)::smallint as max_s,
           (sum(x.volt_v * (least(x.e, g.blk + 300) - greatest(x.ts, g.blk)))
              / nullif(sum(least(x.e, g.blk + 300) - greatest(x.ts, g.blk)) filter (where x.volt_v is not null), 0))::real as volt_avg,
           -- the block's own counter: one held over from before midnight is yesterday's
           (array_agg(x.today_kwh order by x.ts desc) filter (where x.ts >= g.blk and x.today_kwh is not null))[1]::real as today_kwh
      from xs x
      cross join lateral generate_series(greatest(x.ts, a) - greatest(x.ts, a) % 300, x.e - 1, 300) g(blk)
     where x.e > x.ts and x.e > a
     group by g.blk, x.sn, x.no
  ),
  sins as (
  insert into plants.string_5m as o (plant_id, ts, sn, no, covered_s, wh, max_w, max_s, volt_avg, today_kwh)
  select p_plant, sg.blk, sg.sn, sg.no, sg.covered_s, sg.wh, sg.max_w, sg.max_s, sg.volt_avg, sg.today_kwh
    from sg
   order by 2, 3, 4
  on conflict (plant_id, ts, sn, no) do update set
    covered_s = excluded.covered_s, wh = excluded.wh, max_w = excluded.max_w, max_s = excluded.max_s,
    volt_avg = excluded.volt_avg, today_kwh = coalesce(excluded.today_kwh, o.today_kwh)
   where o.ts >= keep or excluded.covered_s >= o.covered_s
  returning 1
  ),
  sdel as (
    delete from plants.string_5m o
     where o.plant_id = p_plant and o.ts >= a and o.ts < b and o.ts >= keep and o.sn <> ''
       and not exists (select 1 from sg where sg.sn = o.sn and sg.no = o.no and sg.blk = o.ts)
  )
  select count(*) into n from ins;

  return n;
end $function$;

CREATE OR REPLACE FUNCTION plants.minute_blocks(p_plant bigint, p_from bigint, p_to bigint)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
-- SOLAR-790, SOLAR-811: plant minutes the brand gives only summed (the plant feed's refill in
-- public.agg_minute) into the blocks of each 5-minute block [p_from, p_to) touches. plants.blocks_build
-- makes them, beside the inverters' own: a rest block (sn = '', rest) of the seconds no inverter of
-- the plant covers, and its grid in plants.plant_5m. One build per run of blocks with feed minutes, so
-- a day's refill of a few gaps does not rebuild the whole day. Returns the rest blocks there after it.
declare
  a bigint := p_from - p_from % 300;
  z bigint := p_to + (300 - p_to % 300) % 300;   -- whole blocks
  r record;
  n int;
begin
  if p_from is null or p_to is null or p_to <= p_from then return 0; end if;
  for r in
    select min(x.blk) as lo, max(x.blk) + 300 as hi
      from (select y.blk, y.blk - 300 * row_number() over (order by y.blk) as run
              from (select f.ts - f.ts % 300 as blk from public.agg_minute f
                     where f.plant_id = p_plant and f.ts >= a and f.ts < z and f.source = 'plantfeed'
                    -- and a rest block whose minutes went
                    union select o.ts from plants.inverter_5m o
                     where o.plant_id = p_plant and o.sn = '' and o.rest and o.ts >= a and o.ts < z) y) x
     group by x.run order by 1
  loop
    perform plants.blocks_build(p_plant, r.lo, r.hi);
  end loop;
  select count(*) into n from plants.inverter_5m o where o.plant_id = p_plant and o.sn = '' and o.rest and o.ts >= a and o.ts < z;
  return n;
end $function$;

CREATE OR REPLACE FUNCTION plants.block_slots(p_plant bigint, p_from bigint, p_to bigint)
 RETURNS TABLE(ts bigint, pv_w double precision, load_w double precision, batt_w double precision, grid_w double precision, soc double precision, est boolean, pv_max real, pv_max_ts bigint, load_max real, load_max_ts bigint, grid_max real, grid_max_ts bigint)
 LANGUAGE sql
 STABLE
AS $function$
  -- SOLAR-790 step 3: a plant's 5-minute slots that start in [p_from, p_to), as the day graph and the
  -- CSV show them, from the blocks (plants.block_rows, the one read). Each inverter's watts are its
  -- average over the seconds its block covers, the plant's their sum; battery + = charging. The grid
  -- from the plant's net grid (plants.plant_5m), as the figures. soc: the inverters' last charges'
  -- mean. est: no second of the slot read live (the brand's history only). The peaks: the slot's top
  -- moment with every inverter known, and when (plants.plant_5m); a slot without one (history summed
  -- into blocks) its average, at its start. A slot with nothing covered is not returned.
  -- No search_path and no security definer, so the callers' queries take it in
  -- A slot with a rest block (the plant feed's share where not every inverter read, SOLAR-811): its
  -- energy over the time it covers, the longest inverter's and the seconds no inverter read (the rest's)
  with r as (
    select b.*, nullif(b.covered_s, 0) as cs from plants.block_rows(p_plant, p_from, p_to) b where b.covered_s > 0 or b.rest
  ),
  x as (
    select r.ts, case when bool_or(r.rest)
                      then nullif(least(300, coalesce(max(r.covered_s) filter (where not r.rest), 0)
                                             + coalesce(sum(r.covered_s) filter (where r.rest), 0)), 0) end as u
      from r group by r.ts
  ),
  b as (
    select r.ts,
           case when x.u is null then sum(r.pv_wh * 3600.0 / r.cs) else sum(r.pv_wh) * 3600.0 / x.u end as pv_w,
           case when x.u is null then sum(r.load_wh * 3600.0 / r.cs) else sum(r.load_wh) * 3600.0 / x.u end as load_w,
           case when x.u is null
                then sum((coalesce(r.chg_wh, 0) - coalesce(r.dis_wh, 0)) * 3600.0 / r.cs) filter (where r.chg_wh is not null or r.dis_wh is not null)
                else sum(coalesce(r.chg_wh, 0) - coalesce(r.dis_wh, 0)) filter (where r.chg_wh is not null or r.dis_wh is not null) * 3600.0 / x.u end as batt_w,
           coalesce(avg(r.soc_last) filter (where not r.rest), avg(r.soc_last)) as soc, coalesce(sum(r.live_s), 0) = 0 as est,
           x.u is not null as has_rest
      from r join x on x.ts = r.ts
     group by r.ts, x.u
  )
  -- (a slot with a rest block: its peak is never below its average, which the feed's minutes raise)
  select b.ts, b.pv_w, b.load_w, b.batt_w, y.grid_w, b.soc, b.est,
         coalesce(case when b.has_rest then greatest(g.pv_max_w, b.pv_w::real) else g.pv_max_w end, b.pv_w::real),
         b.ts + case when g.pv_max_w is not null and not (b.has_rest and coalesce(b.pv_w > g.pv_max_w, false)) then g.pv_max_s else 0 end,
         coalesce(case when b.has_rest then greatest(g.load_max_w, b.load_w::real) else g.load_max_w end, b.load_w::real),
         b.ts + case when g.load_max_w is not null and not (b.has_rest and coalesce(b.load_w > g.load_max_w, false)) then g.load_max_s else 0 end,
         coalesce(case when b.has_rest then greatest(g.grid_max_w, y.grid_w::real) else g.grid_max_w end, y.grid_w::real),
         b.ts + case when g.grid_max_w is not null and not (b.has_rest and coalesce(y.grid_w > g.grid_max_w, false)) then g.grid_max_s else 0 end
    from b left join plants.plant_5m g on g.plant_id = p_plant and g.ts = b.ts
    cross join lateral (select (g.bought_wh - g.sold_wh) * 3600.0 / nullif(g.covered_s, 0) as grid_w) y
$function$;

CREATE OR REPLACE FUNCTION public.api_export(p_from date, p_to date, p_plant bigint DEFAULT NULL::bigint)
 RETURNS text
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
declare
  pid bigint := public.my_plant(p_plant);
  tz  text;
  lo  bigint;
  hi  bigint;
  body text;
begin
  if pid is null then
    raise exception 'no plant' using errcode = '42501';
  end if;
  if p_from is null or p_to is null or p_to < p_from then
    raise exception 'bad range' using errcode = '22023';
  end if;
  if p_to - p_from > 365 then
    raise exception 'range too long' using errcode = '22023';
  end if;

  tz := public.plant_tz(pid);
  lo := public.day_start_epoch_tz(p_from, tz);
  hi := public.day_start_epoch_tz(p_to + 1, tz);

  -- SOLAR-808: one row per 5-minute block, read as every figure reads them (plants.block_rows, the
  -- plant's grid from plants.plant_5m), so the kWh columns add up to the app's figures. Watts: the
  -- block's average while read (each inverter over the seconds it covered, the inverters added; a
  -- block with the plant feed's rest, SOLAR-811: its energy over the time it covers, as plants.block_slots).
  with r as (
    select b.ts, b.sn, nullif(b.covered_s, 0) as cs, b.covered_s, b.pv_wh::numeric as pv_wh, b.load_wh::numeric as load_wh,
           b.chg_wh::numeric as chg_wh, b.dis_wh::numeric as dis_wh, b.soc_last, b.rest
      from plants.block_rows(pid, lo, hi) b where b.covered_s > 0 or b.rest
  ),
  u as (
    select r.ts, case when bool_or(r.rest)
                      then nullif(least(300, coalesce(max(r.covered_s) filter (where not r.rest), 0)
                                             + coalesce(sum(r.covered_s) filter (where r.rest), 0)), 0) end as u
      from r group by r.ts
  ),
  i as (
    select r.ts, sum(r.pv_wh) as pv, sum(r.load_wh) as home, sum(r.chg_wh) as chg, sum(r.dis_wh) as dis,
           case when u.u is null then sum(r.pv_wh * 3600.0 / r.cs) else sum(r.pv_wh) * 3600.0 / u.u end as pv_w,
           case when u.u is null then sum(r.load_wh * 3600.0 / r.cs) else sum(r.load_wh) * 3600.0 / u.u end as home_w,
           case when u.u is null then sum(r.chg_wh * 3600.0 / r.cs) else sum(r.chg_wh) * 3600.0 / u.u end as chg_w,
           case when u.u is null then sum(r.dis_wh * 3600.0 / r.cs) else sum(r.dis_wh) * 3600.0 / u.u end as dis_w,
           coalesce(avg(r.soc_last) filter (where not r.rest), avg(r.soc_last)) as soc
      from r join u on u.ts = r.ts
     group by r.ts, u.u
  ),
  g as (
    select g.ts, g.bought_wh::numeric as grid, g.bought_wh::numeric * 3600 / g.covered_s as grid_w
      from plants.plant_5m g where g.plant_id = pid and g.ts >= lo and g.ts < hi and g.covered_s > 0
  ),
  j as (
    select coalesce(i.ts, g.ts) as ts, i.pv, i.home, g.grid, i.chg, i.dis,
           i.pv_w, i.home_w, g.grid_w, i.chg_w, i.dis_w, i.soc
      from i full join g on g.ts = i.ts
  ),
  -- each row's kWh is the step in the running total, rounded: any run of rows adds up to its own
  -- total within 0.0001 kWh, however long (rounding each row alone drifts over a year)
  c as (
    select j.*, round(sum(coalesce(j.pv, 0)) over w / 1000, 4) as c_pv, round(sum(coalesce(j.home, 0)) over w / 1000, 4) as c_home,
           round(sum(coalesce(j.grid, 0)) over w / 1000, 4) as c_grid, round(sum(coalesce(j.chg, 0)) over w / 1000, 4) as c_chg,
           round(sum(coalesce(j.dis, 0)) over w / 1000, 4) as c_dis
      from j window w as (order by j.ts)
  ),
  x as (
    select c.*, c.c_pv - coalesce(lag(c.c_pv) over w, 0) as k_pv, c.c_home - coalesce(lag(c.c_home) over w, 0) as k_home,
           c.c_grid - coalesce(lag(c.c_grid) over w, 0) as k_grid, c.c_chg - coalesce(lag(c.c_chg) over w, 0) as k_chg,
           c.c_dis - coalesce(lag(c.c_dis) over w, 0) as k_dis
      from c window w as (order by c.ts)
  )
  select string_agg(
           -- not concat_ws: it drops a null and shifts the columns left
           to_char(public.local_ts_tz(x.ts, tz), 'YYYY-MM-DD HH24:MI')
             || ',' || coalesce(round(x.pv_w::numeric)::text, '')   || ',' || case when x.pv is not null then x.k_pv::text else '' end
             || ',' || coalesce(round(x.home_w::numeric)::text, '') || ',' || case when x.home is not null then x.k_home::text else '' end
             || ',' || coalesce(round(x.grid_w::numeric)::text, '') || ',' || case when x.grid is not null then x.k_grid::text else '' end
             || ',' || coalesce(round(x.chg_w::numeric)::text, '')  || ',' || case when x.chg is not null then x.k_chg::text else '' end
             || ',' || coalesce(round(x.dis_w::numeric)::text, '')  || ',' || case when x.dis is not null then x.k_dis::text else '' end
             || ',' || coalesce(round(x.soc::numeric)::text, ''),
           e'\n' order by x.ts)
    into body
    from x;

  return 'Time,Solar (W),Solar (kWh),Home (W),Home (kWh),From grid (W),From grid (kWh),'
         || 'Battery charging (W),Battery charging (kWh),Battery discharging (W),Battery discharging (kWh),Battery (%)'
         || e'\n' || coalesce(body || e'\n', '');
end $function$;

CREATE OR REPLACE FUNCTION plants.day_flows_raw(p_plant bigint, p_day date)
 RETURNS double precision[]
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  lo bigint := public.day_start_epoch_tz(p_day, plants.tz(p_plant));
  hi bigint := public.day_start_epoch_tz(p_day + 1, plants.tz(p_plant));
begin
  -- the day's flows, split per 5-minute block (SOLAR-790: the blocks; each inverter's battery in and
  -- out kept apart, the plant's net grid). kWh. null: no blocks that day (plpgsql: the plan is kept
  -- between calls). A rest block (SOLAR-811) counts with no seconds of its own: its energy is the share
  -- of inverters that did not read while others did
  return (select case when count(*) > 0 then array[coalesce(sum(f.pv_home), 0), coalesce(sum(f.pv_batt), 0), coalesce(sum(f.pv_grid), 0),
               coalesce(sum(f.batt_home), 0), coalesce(sum(f.batt_grid), 0), coalesce(sum(f.grid_home), 0),
               coalesce(sum(f.grid_batt), 0)]::double precision[] end
    from (select q.ts, sum(q.pv) as pv, sum(q.load) as load, sum(q.chg) as chg, sum(q.dis) as dis, sum(q.imp) as imp, sum(q.exp) as exp
            from (select b.ts, b.pv_wh as pv, b.load_wh as load, b.chg_wh as chg, b.dis_wh as dis, null::real as imp, null::real as exp
                    from plants.block_rows(p_plant, lo, hi) b where b.covered_s > 0 or b.rest
                  union all
                  select g.ts, null, null, null, null, g.bought_wh, g.sold_wh
                    from plants.plant_5m g where g.plant_id = p_plant and g.ts >= lo and g.ts < hi and g.covered_s > 0) q
           group by q.ts) s
    cross join lateral (select greatest(0, coalesce(s.pv, 0)) / 1000.0 as pv, greatest(0, coalesce(s.load, 0)) / 1000.0 as load,
                               greatest(0, coalesce(s.chg, 0)) / 1000.0 as chg, greatest(0, coalesce(s.dis, 0)) / 1000.0 as dis,
                               greatest(0, coalesce(s.imp, 0)) / 1000.0 as imp, greatest(0, coalesce(s.exp, 0)) / 1000.0 as exp) v
    cross join lateral (select least(v.pv, v.load) as ph) a
    cross join lateral (select least(v.pv - a.ph, v.chg) as pb, least(v.load - a.ph, v.dis) as bh) b
    cross join lateral (select least(v.load - a.ph - b.bh, v.imp) as gh, least(v.pv - a.ph - b.pb, v.exp) as pg) c
    cross join lateral (select a.ph as pv_home, b.pb as pv_batt, c.pg as pv_grid,
                               b.bh as batt_home, greatest(0, least(v.dis - b.bh, v.exp - c.pg)) as batt_grid,
                               c.gh as grid_home, greatest(0, least(v.imp - c.gh, v.chg - b.pb)) as grid_batt) f);
end $function$;

revoke all on function plants.block_rows(bigint, bigint, bigint) from public, anon, authenticated, service_role;

-- the plant feed's buckets as they are now, rebuilt: the blocks with feed minutes (and any rest block),
-- one build per run of them (plants.minute_blocks). The same answer a second time. A build that meets
-- a poll's lock waits and tries again (2 s each)
do $rebuild$
declare r record; tries int;
begin
  for r in select plant_id, min(ts) as lo, max(ts) + 1 as hi from public.agg_minute
            where source = 'plantfeed' group by plant_id order by plant_id loop
    tries := 0;
    loop
      begin
        perform plants.minute_blocks(r.plant_id, r.lo, r.hi);
        exit;
      exception when lock_not_available then
        tries := tries + 1;
        if tries >= 10 then raise; end if;
      end;
    end loop;
  end loop;
end $rebuild$;
