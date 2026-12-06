-- SOLAR-790 plan 3b: public.agg_minute stops being written, so it can go (plan 2).
--   the plant feed's minutes (a history day's refill where no inverter's own history came) go to
--     plants.feed_minute, kept as long as the raw readings (private.rollup_old_days drops them):
--     plants.blocks_build reads them there to make the feed's rest blocks, as it read agg_minute's
--     'plantfeed' rows. The last 8 days' are copied over.
-- Going back: the functions as in the migrations before this one; plants.feed_minute can stay.

begin;
set local lock_timeout = '5s';

create table if not exists plants.feed_minute (
  plant_id bigint not null,
  ts bigint not null,                -- the minute's start
  pv_w integer, load_w integer,
  batt_w integer,                    -- + = charging
  grid_w integer, soc integer,
  primary key (plant_id, ts)
);
alter table plants.feed_minute enable row level security;
revoke all on plants.feed_minute from public, anon, authenticated;

insert into plants.feed_minute (plant_id, ts, pv_w, load_w, batt_w, grid_w, soc)
select a.plant_id, a.ts, a.pv_w, a.load_w, a.batt_w, a.grid_w, a.soc
  from public.agg_minute a
 where a.source = 'plantfeed' and a.plant_id is not null
   and a.ts >= extract(epoch from ((now() at time zone 'UTC')::date - 8)::timestamp at time zone 'UTC')::bigint
on conflict do nothing;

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
      from plants.feed_minute x
     where x.plant_id = p_plant and x.ts >= a and x.ts < b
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
  -- SOLAR-811: the plant feed's minutes (the brand's plant sums, plants.feed_minute) count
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
-- plants.feed_minute) into the blocks of each 5-minute block [p_from, p_to) touches. plants.blocks_build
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
              from (select f.ts - f.ts % 300 as blk from plants.feed_minute f
                     where f.plant_id = p_plant and f.ts >= a and f.ts < z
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


CREATE OR REPLACE FUNCTION history.bank_minutes(p_id bigint, p_claim uuid, p_rows jsonb, p_source text, p_at timestamp with time zone DEFAULT now())
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
 SET lock_timeout TO '1s'
 SET statement_timeout TO '10s'
AS $function$
declare pl bigint := history.held('day', p_id, p_claim, p_at); n int;
begin
  if p_source = 'plantfeed' then
    -- the plant feed's minutes (plant sums, + = charging): kept as long as the raw readings (SOLAR-790
    -- plan 3b; private.rollup_old_days drops them), the input of their blocks
    with ins as (
      insert into plants.feed_minute as f (plant_id, ts, pv_w, load_w, batt_w, grid_w, soc)
      select pl, (r->>'ts')::bigint,
             nullif(r->>'pv_w','')::integer,   nullif(r->>'load_w','')::integer,
             nullif(r->>'batt_w','')::integer, nullif(r->>'grid_w','')::integer,
             nullif(r->>'soc','')::integer
        from jsonb_array_elements(p_rows) r
      on conflict (plant_id, ts) do update
        set pv_w = excluded.pv_w, load_w = excluded.load_w, batt_w = excluded.batt_w,
            grid_w = excluded.grid_w, soc = excluded.soc
      returning 1)
    select count(*) into n from ins;
  else
    perform set_config('billing.guarded', 'on', true);
    n := public.q_insert_recovered(pl, p_rows, p_source);
    perform set_config('billing.guarded', 'off', true);
  end if;
  -- a build holds the plant's locks for well under a second; the 5 s only spares a slow one a refill's retry
  if n > 0 then perform set_config('lock_timeout', '5s', true); end if;
  -- the plant feed's minutes are plant sums: their blocks, where no inverter's own covers them (SOLAR-790)
  if n > 0 and p_source = 'plantfeed' then
    perform plants.minute_blocks(pl, (select min((r->>'ts')::bigint) from jsonb_array_elements(p_rows) r),
                                     (select max((r->>'ts')::bigint) from jsonb_array_elements(p_rows) r) + 1);
  end if;
  if n > 0 then
    perform plants.now_banked(pl, p_rows, p_at);
  end if;
  return n;
end $function$;


CREATE OR REPLACE PROCEDURE private.rollup_old_days(IN p_days integer DEFAULT 31, IN p_cap interval DEFAULT '00:01:00'::interval, IN p_target_rows integer DEFAULT 25000, IN p_slow interval DEFAULT '00:00:02'::interval)
 LANGUAGE plpgsql
AS $procedure$
declare
  cutoff  bigint := extract(epoch from ((now() at time zone 'UTC')::date - p_days)::timestamp at time zone 'UTC')::bigint;
  started timestamptz := clock_timestamp();
  my_pid  integer := pg_backend_pid();
  my_qs   timestamptz;
  skip    oid[] := '{}';
  c record; pr record;
  est double precision; w integer; t_to bigint; n_in bigint; n_out bigint;
  p bigint; live boolean; got boolean;
  t_key timestamptz; slow_ms integer := 0; slow_part text; busy boolean; have boolean; waits boolean;
begin
  if not private.jobs_on() then return; end if;   -- a restored copy keeps its raw days (0339)
  if p_days is null or p_days < 1 then
    raise exception 'rollup_old_days: p_days must be 1 or more, got %', p_days;
  end if;
  -- the plant feed's minutes go with the raw days (SOLAR-790 plan 3b): their blocks hold them after
  delete from plants.feed_minute where ts < cutoff;
  commit;
  select query_start into my_qs from pg_stat_activity where pid = my_pid;

  -- register partitions past the line; forget rows whose partition is gone or changed
  -- a partition replaced under the same name after part of it was rolled up: the new
  -- rows can't overwrite the buckets already written (on conflict do nothing), so stop
  -- and alert rather than drop the new raw rows. Clear by hand once checked.
  if exists (select 1 from private.rollup_progress g
              where g.next_ts > g.lo and to_regclass(format('public.%I', g.part_name)) is not null
                and not private.rollup_part_ok(g.part_oid, g.part_name, g.parent, g.lo, g.hi)) then
    raise exception 'rollup_old_days: % replaced after part of it was rolled up; check its 5-minute rows, then delete its rollup_progress row',
      (select string_agg(g.part_name, ', ') from private.rollup_progress g
        where g.next_ts > g.lo and to_regclass(format('public.%I', g.part_name)) is not null
          and not private.rollup_part_ok(g.part_oid, g.part_name, g.parent, g.lo, g.hi));
  end if;
  delete from private.rollup_progress g
   where not private.rollup_part_ok(g.part_oid, g.part_name, g.parent, g.lo, g.hi);
  for c in
    select p.relname as parent, ch.oid, ch.relname as name, ch.reltuples,
           private.partbound_epoch(pg_get_expr(ch.relpartbound, ch.oid), 'FROM') as lo,
           private.partbound_epoch(pg_get_expr(ch.relpartbound, ch.oid), 'TO')   as hi
      from pg_inherits i
      join pg_class ch on ch.oid = i.inhrelid
      join pg_class p  on p.oid  = i.inhparent
     where i.inhparent in ('public.readings'::regclass, 'public.strings'::regclass)
     order by 6, 1
  loop
    continue when c.hi > cutoff;
    -- a monthly, default or open-ended partition: not this job's
    if c.lo is null or c.hi is null or c.hi - c.lo <> 86400 or c.lo % 300 <> 0 then
      raise notice 'rollup_old_days: % is not a day partition, skipped', c.name;
      continue;
    end if;
    continue when exists (select 1 from private.rollup_progress where part_oid = c.oid);
    -- a raw day whose minutes agg_minute_rollup has not rolled up yet: it reads these raw rows to
    -- know which inverter read a refilled minute, so leave the day until it has (SOLAR-790 step 4)
    continue when c.parent = 'readings'
              and exists (select 1 from public.agg_minute a
                           where a.ts >= c.lo and a.ts < c.hi and a.plant_id is not null);
    -- rows a day: the planner's count, or the size on disk when it has none yet
    -- (pg_relation_size locks the table, so only for one not registered yet)
    est := greatest(c.reltuples, pg_relation_size(c.oid) / case when c.parent = 'readings' then 200 else 80 end, 1);
    w := least(86400, greatest(300, floor(p_target_rows * 86400.0 / est / 300) * 300))::integer;
    insert into private.rollup_progress (part_oid, part_name, parent, lo, hi, next_ts, width)
    values (c.oid, c.name, c.parent, c.lo, c.hi, c.lo, w)
    on conflict (part_oid) do nothing;
  end loop;
  commit;

  <<work>>
  loop
    exit when clock_timestamp() - started > p_cap;
    select * into pr from private.rollup_progress
     where hi <= cutoff and part_oid <> all (skip) order by lo, parent limit 1;
    exit when not found;
    -- minutes banked into a registered raw day since (a History refill): wait for agg_minute_rollup
    if pr.parent = 'readings' and exists (select 1 from public.agg_minute a
                                           where a.ts >= pr.lo and a.ts < pr.hi and a.plant_id is not null) then
      skip := skip || pr.part_oid;
      continue;
    end if;

    if pr.next_ts < pr.hi or cardinality(pr.redo) > 0 then
      -- ── a slice or a redo: the key, then the partition as registered ──
      if not private.rollup_try_key() then exit work; end if;
      select * into pr from private.rollup_progress where part_oid = pr.part_oid;
      if not found then commit; continue; end if;
      -- never wait for the table while holding the key: a history delete waits on the key
      busy := false;
      begin
        execute format('lock table public.%I in access share mode nowait', pr.part_name);
      exception
        when undefined_table then null;
        when lock_not_available then busy := true;
      end;
      if busy then commit; exit work; end if;
      if not private.rollup_part_ok(pr.part_oid, pr.part_name, pr.parent, pr.lo, pr.hi) then
        if pr.next_ts > pr.lo and to_regclass(format('public.%I', pr.part_name)) is not null then
          raise exception 'rollup_old_days: % replaced after part of it was rolled up; check its 5-minute rows, then delete its rollup_progress row',
            pr.part_name;
        end if;
        -- dropped, or replaced before any slice: forget it; a new one registers next run
        raise notice 'rollup_old_days: % changed since it was registered, progress dropped', pr.part_name;
        delete from private.rollup_progress where part_oid = pr.part_oid;
        commit;
        continue;
      end if;
      -- another run finished it meanwhile: let go of the key before the drop
      if pr.next_ts >= pr.hi and cardinality(pr.redo) = 0 then commit; continue; end if;
    end if;

    if pr.next_ts < pr.hi then
      -- ── a slice: mark it, then do it ──
      w := pr.width;
      if pr.attempt_pid is not null then
        perform pg_stat_clear_snapshot();
        select exists (select 1 from pg_stat_activity
                        where pid = pr.attempt_pid and pid <> my_pid
                          and state = 'active' and query_start = pr.attempt_qstart) into live;
        if live then commit; exit work; end if;
        -- the last slice died: half as wide for the rest of this partition
        w := greatest(300, (pr.attempt_width / 2 / 300) * 300);
        raise notice 'rollup_old_days: % slice of % s died, now % s', pr.part_name, pr.attempt_width, w;
      end if;
      update private.rollup_progress
         set width = w, attempt_width = w, attempt_pid = my_pid, attempt_qstart = my_qs, updated_at = now()
       where part_oid = pr.part_oid;
      commit;

      if not private.rollup_try_key() then
        -- a history delete or the sign check came in between: undo our mark, try later
        update private.rollup_progress set attempt_width = null, attempt_pid = null, attempt_qstart = null
         where part_oid = pr.part_oid and attempt_pid = my_pid and attempt_qstart = my_qs;
        commit;
        exit work;
      end if;
      t_key := clock_timestamp();
      select * into pr from private.rollup_progress where part_oid = pr.part_oid;
      if not found or pr.attempt_pid is distinct from my_pid or pr.attempt_qstart is distinct from my_qs then
        commit; continue;
      end if;
      -- never wait for the table while holding the key: a history delete waits on the key
      busy := false;
      begin
        execute format('lock table public.%I in access share mode nowait', pr.part_name);
      exception
        when undefined_table then null;
        when lock_not_available then busy := true;
      end;
      if busy then
        update private.rollup_progress set attempt_width = null, attempt_pid = null, attempt_qstart = null
         where part_oid = pr.part_oid and attempt_pid = my_pid and attempt_qstart = my_qs;
        commit;
        exit work;
      end if;
      if not private.rollup_part_ok(pr.part_oid, pr.part_name, pr.parent, pr.lo, pr.hi) then
        commit; continue;   -- the check at the top of the next turn forgets it
      end if;
      t_to := least(pr.next_ts + pr.width, pr.hi);
      execute format('select count(*) from public.%I where ts >= %s and ts < %s', pr.part_name, pr.next_ts, t_to)
        into n_in;
      perform private.rollup_partition(pr.parent, pr.part_name, pr.next_ts, t_to);
      update private.rollup_progress
         set next_ts = t_to, rows_in = rows_in + n_in,
             attempt_width = null, attempt_pid = null, attempt_qstart = null, updated_at = now()
       where part_oid = pr.part_oid;
      commit;
      if clock_timestamp() - t_key > p_slow and pr.width > 300 then
        -- held the key too long: narrower from the next slice on
        update private.rollup_progress set width = greatest(300, (width / 2 / 300) * 300)
         where part_oid = pr.part_oid;
        commit;
      elsif pr.width = 300 and extract(epoch from clock_timestamp() - t_key) * 1000 > slow_ms then
        -- the slowest slice that can't get narrower: the early warning for SOLAR-659
        slow_ms := (extract(epoch from clock_timestamp() - t_key) * 1000)::integer;
        slow_part := pr.part_name;
      end if;

    elsif cardinality(pr.redo) > 0 then
      -- ── one plant again, from raw rows its sign check flipped (readings only) ──
      p := pr.redo[1];
      if pr.parent = 'readings' then
        delete from public.readings_5m where plant_id = p and ts >= pr.lo and ts < pr.hi;
        n_out := private.rollup_partition(pr.parent, pr.part_name, pr.lo, pr.hi, p);
        raise notice 'rollup_old_days: % redone for plant %, % buckets', pr.part_name, p, n_out;
      end if;
      update private.rollup_progress set redo = array_remove(redo, p), updated_at = now()
       where part_oid = pr.part_oid;
      commit;

    else
      -- ── the drop: every lock without waiting, a few tries ──
      got := false;
      for i in 1..10 loop
        waits := false;
        begin
          execute format('lock table only public.%I in access exclusive mode nowait', pr.parent);
          if not pg_try_advisory_xact_lock(8, 651) then
            raise exception 'rollup key busy' using errcode = 'lock_not_available';
          end if;
          select * into pr from private.rollup_progress where part_oid = pr.part_oid;
          have := found;
          if have then
            -- the child too, before reading its bounds (that locks it), all without waiting
            begin
              execute format('lock table public.%I in access exclusive mode nowait', pr.part_name);
            exception when undefined_table then
              null;
            end;
            -- no History refill can bank a minute of this day between the check below and the drop
            if pr.parent = 'readings' then
              lock table public.agg_minute in share mode nowait;
            end if;
          end if;
          if not have then
            null;   -- another run dropped it
          elsif not private.rollup_part_ok(pr.part_oid, pr.part_name, pr.parent, pr.lo, pr.hi) then
            if to_regclass(format('public.%I', pr.part_name)) is not null then
              raise exception 'rollup_old_days: % replaced after part of it was rolled up; check its 5-minute rows, then delete its rollup_progress row',
                pr.part_name;
            end if;
            delete from private.rollup_progress where part_oid = pr.part_oid;
          elsif pr.parent = 'readings' and exists (select 1 from public.agg_minute a
                                                    where a.ts >= pr.lo and a.ts < pr.hi and a.plant_id is not null) then
            waits := true;   -- a minute banked since the check above: wait for agg_minute_rollup
          elsif pr.next_ts >= pr.hi and cardinality(pr.redo) = 0 then
            execute format('drop table public.%I', pr.part_name);
            insert into private.partitions_dropped (partition_name, upper_bound, rows_dropped)
            values (pr.part_name, to_timestamp(pr.hi), pr.rows_in)
            on conflict (partition_name) do update
              set dropped_at = now(), upper_bound = excluded.upper_bound, rows_dropped = excluded.rows_dropped;
            delete from private.rollup_progress where part_oid = pr.part_oid;
          end if;
          got := true;
        exception when lock_not_available then
          got := false;
        end;
        if got then
          commit;
          if waits then skip := skip || pr.part_oid; end if;
          exit;
        end if;
        rollback;
        perform pg_sleep(0.2);
      end loop;
      if not got then
        raise notice 'rollup_old_days: % busy, drop left for the next run', pr.part_name;
        skip := skip || pr.part_oid;
      end if;
    end if;
  end loop;

  -- the slow-slice alarm stays up for 24 h, so the cron check can't miss a one-off
  if slow_ms > extract(epoch from p_slow) * 1000 then
    insert into private.rollup_slow (part_name, ms) values (slow_part, slow_ms);
  end if;
  delete from private.rollup_slow where at < now() - interval '30 days';
  commit;

  -- a raw day waiting for agg_minute_rollup is not stuck: that job has its own check
  if exists (select 1 from private.rollup_progress g where g.created_at < now() - interval '24 hours'
              and not (g.parent = 'readings' and exists (select 1 from public.agg_minute a
                        where a.ts >= g.lo and a.ts < g.hi and a.plant_id is not null))) then
    raise exception 'rollup_old_days: % waiting over 24 h, not yet rolled up and dropped',
      (select string_agg(g.part_name, ', ' order by g.lo, g.parent) from private.rollup_progress g
        where g.created_at < now() - interval '24 hours'
          and not (g.parent = 'readings' and exists (select 1 from public.agg_minute a
                    where a.ts >= g.lo and a.ts < g.hi and a.plant_id is not null)));
  end if;
  select part_name, ms into slow_part, slow_ms from private.rollup_slow
   where at > now() - interval '24 hours' order by ms desc limit 1;
  if found then
    raise exception 'rollup_old_days: a 300 s slice of % held the rollup key % ms in the last 24 h; plants are near the limit, see SOLAR-659',
      slow_part, slow_ms;
  end if;
end $procedure$;


CREATE OR REPLACE PROCEDURE private.history_delete_run(IN p_cap interval DEFAULT '00:00:45'::interval, IN p_batch integer DEFAULT 5000)
 LANGUAGE plpgsql
AS $procedure$  -- no SET clause: a procedure with one cannot COMMIT
declare
  started timestamptz := clock_timestamp();
  q record;
  c record;
  t text;
  k text;
  n bigint;
  pass_rows bigint;
  t0 timestamptz;
  got boolean;
  no_fence boolean := false;
  busy bigint[] := '{}';   -- plants whose last step met a lock: the next run takes them
  details jsonb;
begin
  if not private.jobs_on() then return; end if;   -- a restored copy deletes nothing (0339)
  -- one run at a time; a session lock, as each commit lets transaction locks go
  if not pg_try_advisory_lock(8, 6590) then return; end if;

  <<plants>>
  loop
    exit when clock_timestamp() - started > p_cap;
    -- without the fence this run, only plants already fenced
    select * into q from private.history_delete_queue where (not no_fence or fenced_at is not null)
       and plant_id <> all (busy)
     order by queued_at, plant_id limit 1;
    exit when not found;

    -- the writers with no version check that began before the plant was listed end first;
    -- try, never queue for it (a queued take would stall every writer behind it)
    if q.fenced_at is null then
      t0 := clock_timestamp();
      got := false;
      for i in 1..50 loop
        if pg_try_advisory_xact_lock(8, 659) then got := true; exit; end if;
        perform pg_sleep(0.1);
      end loop;
      if not got then no_fence := true; continue; end if;
      update private.history_delete_queue
         set fenced_at = clock_timestamp(), wait_ms = wait_ms + round(extract(epoch from clock_timestamp() - t0) * 1000)
       where plant_id = q.plant_id;
      commit;
    end if;

    pass_rows := 0;
    -- raw minutes: one day partition at a time
    for c in select ch.oid::regclass::text as rel, pa.relname as parent
               from pg_inherits i join pg_class ch on ch.oid = i.inhrelid join pg_class pa on pa.oid = i.inhparent
              where i.inhparent in ('public.readings'::regclass, 'public.strings'::regclass)
              order by pa.relname, ch.relname loop
      loop
        exit plants when clock_timestamp() - started > p_cap;
        t0 := clock_timestamp();
        begin
          execute format('delete from %s where ctid = any (array(select ctid from %s where plant_id = $1 limit $2))', c.rel, c.rel)
            using q.plant_id, p_batch;
          get diagnostics n = row_count;
        exception when undefined_table then
          n := 0;   -- the nightly rollup dropped the day meanwhile
        end;
        update private.history_delete_queue
           set raw_ms = raw_ms + round(extract(epoch from clock_timestamp() - t0) * 1000),
               counts = counts || jsonb_build_object(c.parent, coalesce((counts->>c.parent)::bigint, 0) + n)
         where plant_id = q.plant_id;
        commit;
        pass_rows := pass_rows + n;
        exit when n < p_batch;
      end loop;
    end loop;

    -- a rollup slice that read the raw rows before they went ends first, so its 5-minute
    -- rows are there to delete below (it holds (8, 651) exclusive; nothing is locked here).
    -- Tried, not waited for: the run keeps to its cap; the next run carries on.
    t0 := clock_timestamp();
    got := false;
    for i in 1..50 loop
      if pg_try_advisory_xact_lock_shared(8, 651) then got := true; exit; end if;
      perform pg_sleep(0.1);
    end loop;
    exit plants when not got;
    update private.history_delete_queue set wait_ms = wait_ms + round(extract(epoch from clock_timestamp() - t0) * 1000)
     where plant_id = q.plant_id;
    commit;

    -- sources before what is made from them
    foreach t in array array['public.agg_minute', 'plants.feed_minute', 'public.inverter_history', 'public.readings_5m', 'public.strings_5m',
                             'public.agg_5m', 'public.inverter_history_5m', 'public.plant_energy',
                             'private.gaps', 'plants.day_energy', 'plants.inverter_5m',
                             'plants.string_5m', 'plants.plant_5m', 'plants.day_checks', 'plants.inverter_holds', 'plants.inverter_spans', 'history.minute_days',
                             'history.month_fetches',
                             'history.totals_days'] loop
      k := split_part(t, '.', 2);
      loop
        exit plants when clock_timestamp() - started > p_cap;
        t0 := clock_timestamp();
        execute format('delete from %s where ctid = any (array(select ctid from %s where plant_id = $1 limit $2))', t, t)
          using q.plant_id, p_batch;
        get diagnostics n = row_count;
        update private.history_delete_queue
           set rest_ms = rest_ms + round(extract(epoch from clock_timestamp() - t0) * 1000),
               counts = counts || jsonb_build_object(k, coalesce((counts->>k)::bigint, 0) + n)
         where plant_id = q.plant_id;
        commit;
        pass_rows := pass_rows + n;
        exit when n < p_batch;
      end loop;
    end loop;

    -- a whole pass found nothing: the last step takes the settings of a plant nobody keeps
    -- (SOLAR-749; plants.purge looks again, under the plant's lock), then it is done
    update private.history_delete_queue set passes = passes + 1 where plant_id = q.plant_id;
    if pass_rows = 0 then
      begin
        details := plants.purge(q.plant_id);
      exception when lock_not_available or deadlock_detected then
        busy := busy || q.plant_id;
      end;
    end if;
    if pass_rows = 0 and q.plant_id <> all (busy) then
      insert into private.history_delete_log (plant_id, caller, timeout, wait_ms, raw_ms, rest_ms, counts)
      select plant_id, 'worker', current_setting('statement_timeout', true), wait_ms, raw_ms, rest_ms, counts || coalesce(details, '{}')
        from private.history_delete_queue where plant_id = q.plant_id;
      delete from private.history_delete_queue where plant_id = q.plant_id;
    end if;
    commit;
  end loop;

  perform pg_advisory_unlock(8, 6590);
end $procedure$;


commit;
