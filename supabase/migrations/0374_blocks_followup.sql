-- SOLAR-790 step 1 follow-up (Sol and Neon reviews of 0362 and of this change):
--   plants.blocks_build: inside the raw readings' days a block the rebuild leaves empty goes
--     (inverter, plant and string blocks); at each moment the live reading while its hold lasts, else
--     the history sample while its hold lasts (history goes on after a short live hold, and votes on
--     the grid as of its own time); two uploads dated the same second keep one (settled, then the
--     later read); an upload read up to 30 min past the window still dates its block; one build of a
--     plant at a time (advisory lock), cut at the clock as of the lock; an inverter read only after
--     the window counts for the plant only with a sample in it; planned on each call.
--   public.poll_commit: each plant's blocks built on their own; a plant another build holds is skipped,
--     not waited for (the next save builds from 30 min back).
--   plants.day_check: each figure judged on its own coverage, the balance on its least covered part
--     (a counter moving with none of its watts read: not covered); counters read at one boundary
--     block a side holding every counter the inverter reads, the blocks after the first to the second
--     summed; the plant's grid between the inverters' shared boundaries (not judged when they differ); a 5-minute logger's 7 days
--     not judged when a battery counter went back anywhere in them.
-- Going back: each function's body in its last migration before this one (0368; poll_commit 0368).

begin;
set local lock_timeout = '5s';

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

  with inv as (
    select i.sn from private.inverters i where i.plant_id = p_plant
    union select r.sn from public.readings r where r.plant_id = p_plant and r.ts >= a - maxcap and r.ts < b
    union select h.sn from public.inverter_history h where h.plant_id = p_plant and h.ts >= a - maxcap and h.ts < b
  ),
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
  -- the plant's inverters: the known ones, and one whose upload, read late, has a sample here
  invx as (select sn from inv union select sn from live where e > a),
  n_inv as (select count(*) as cnt from invx),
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
  piece as materialized (
    select ev.sn, ev.t, (ev.t2 - ev.t)::int as dur, iv.s, iv.live, iv.pv, iv.load, iv.grid, iv.batt, iv.soc,
           iv.batt_v, iv.batt_c, iv.grid_v, iv.grid_hz, iv.out_v, iv.out_hz, iv.present,
           (iv.pv is not null or iv.load is not null or iv.grid is not null or iv.batt is not null) as powered
      -- the live reading while its hold lasts, else the history sample while its hold lasts: history
      -- under a live hold starts where it ends and goes on after a short one
      from ev join iv on iv.sn = ev.sn and iv.live = coalesce(ev.le > ev.t, false)
                     and iv.s = case when ev.le > ev.t then ev.ls else ev.hs end
     where ev.t2 is not null and ev.t < iv.e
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
    -- the plant at each moment: every inverter known, or the moment does not count. The grid vote is
    -- the newest evidence's: an inverter whose reading started over a minute before another's
    -- newest does not vote
    select p.t, min(p.dur) as dur, sum(p.grid) as grid, sum(p.pv) as pv, sum(p.load) as load,
           count(p.pv) = (select cnt from n_inv) as pv_in, count(p.load) = (select cnt from n_inv) as load_in,
           count(p.grid) = (select cnt from n_inv) as all_in,
           bool_or(p.present) filter (where p.present is not null and p.s >= p.newest - 60) as present
      from (select q.*, max(q.s) filter (where q.present is not null) over (partition by q.t) as newest from piece q) p
     group by p.t
  ),
  pins as (
  insert into plants.plant_5m as o (plant_id, ts, covered_s, bought_wh, sold_wh, voted_s, grid_off_s, off_from, off_to,
                                    pv_max_w, pv_max_s, load_max_w, load_max_s, grid_max_w, grid_max_s)
  select p_plant, m.t - m.t % 300,
         coalesce(sum(m.dur) filter (where m.all_in), 0)::smallint,
         (sum(greatest(m.grid, 0) * m.dur) filter (where m.all_in) / 3600)::real,
         (sum(greatest(-m.grid, 0) * m.dur) filter (where m.all_in) / 3600)::real,
         coalesce(sum(m.dur) filter (where m.present is not null), 0)::smallint,
         -- one inverter On is On
         coalesce(sum(m.dur) filter (where not m.present), 0)::smallint,
         (min(m.t) filter (where not m.present) - (m.t - m.t % 300))::smallint,
         (max(m.t + m.dur) filter (where not m.present) - (m.t - m.t % 300))::smallint,
         -- the peaks: the highest moment with every inverter known, its first second
         max(m.pv) filter (where m.pv_in), ((array_agg(m.t order by m.pv desc, m.t) filter (where m.pv_in))[1] - (m.t - m.t % 300))::smallint,
         max(m.load) filter (where m.load_in), ((array_agg(m.t order by m.load desc, m.t) filter (where m.load_in))[1] - (m.t - m.t % 300))::smallint,
         max(m.grid) filter (where m.all_in), ((array_agg(m.t order by m.grid desc, m.t) filter (where m.all_in))[1] - (m.t - m.t % 300))::smallint
    from m
   group by m.t - m.t % 300
   order by 2
  on conflict (plant_id, ts) do update set
    covered_s = excluded.covered_s, bought_wh = excluded.bought_wh, sold_wh = excluded.sold_wh,
    voted_s = excluded.voted_s, grid_off_s = excluded.grid_off_s, off_from = excluded.off_from, off_to = excluded.off_to,
    pv_max_w = excluded.pv_max_w, pv_max_s = excluded.pv_max_s, load_max_w = excluded.load_max_w, load_max_s = excluded.load_max_s,
    grid_max_w = excluded.grid_max_w, grid_max_s = excluded.grid_max_s
   where o.ts >= keep or excluded.covered_s > o.covered_s
      or (excluded.covered_s = o.covered_s and excluded.voted_s >= o.voted_s)
  returning 1
  ),
  pdel as (
    delete from plants.plant_5m o
     where o.plant_id = p_plant and o.ts >= a and o.ts < b and o.ts >= keep
       and o.ts not in (select distinct m.t - m.t % 300 from m)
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

CREATE OR REPLACE FUNCTION plants.day_check(p_plant bigint, p_day date)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
-- SOLAR-790: one plant-day of blocks judged against the inverters' own counters. Per inverter: solar,
-- home, battery in and out (the plant's battery sign says which raw side is which), counters as the
-- lifetime counter's rise over the day (not judged when the day before has no counter). Per plant:
-- grid bought and sold against the import and export counters times the grid scale, and the balance
-- (solar + bought + battery out less home + sold + battery in: the losses, ours against the
-- counters', 5% of what came in). A figure is flagged when it is off
-- by over 5% and over 0.3 kWh (a small figure's percent says nothing). Counters are read at each
-- inverter's last block with counters in the half hour before each midnight, and the blocks summed
-- are the ones after the first of those, to the second and with it. Grid per inverter is not
-- judged: an inverter's grid watts are its own current, its counter the plant's meter. Only days
-- each figure's blocks cover at least 95% (the balance: its least covered part) are judged (a hole is the history refill's job, and a plant's link
-- day starts mid-day); the rest are kept, unflagged, with what they cover. Fake plants (brand mock)
-- are not checked: their counters never move. A logger that uploads about every 5 minutes (its
-- usual gap, private.hold_s, 300 s or more) has its battery judged over the 7 days to p_day:
-- one reading per 5 minutes stands for 5 minutes while battery power swings each minute, so a day
-- runs up to ~6% either side of the counter while a week sums within ~2%. Returns the figures flagged. The plant's admin alarm ('reading:<plant>') follows its newest checked day.
declare
  tz text := plants.tz(p_plant);
  d0 bigint := public.day_start_epoch_tz(p_day, plants.tz(p_plant));
  d1 bigint := public.day_start_epoch_tz(p_day + 1, plants.tz(p_plant));
  d7 bigint := public.day_start_epoch_tz(p_day - 6, plants.tz(p_plant));
  pos_out boolean := coalesce((select s.batt_positive_means from plants.settings s where s.plant_id = p_plant), 'discharging') = 'discharging';
  scale double precision := public.q_grid_feed_scale(p_plant);
  n int;
begin
  if (select i.brand from plants.plant_info i where i.id = p_plant) = 'mock' then return 0; end if;
  delete from plants.day_checks where plant_id = p_plant and day = p_day;
  with slow as (select u.sn from private.hold_s(p_plant, d1, 'live') u where u.hold_s >= 300),
  -- each inverter's boundary blocks: the last with counters in the half hour before each midnight
  -- (a counter read long before midnight would leave energy out). Its counters are those of its last
  -- live read, so the blocks after one boundary, to the other's and with it, are what they count
  bk as (
    select k.sn, k.ts, case when k.ts < d7 then 7 when k.ts < d0 then 0 else 1 end as side,
           k.pv_total, k.load_total, k.batt_chg_total, k.batt_dis_total, k.grid_in_total, k.grid_out_total
      from plants.inverter_5m k
     where k.plant_id = p_plant and k.sn <> ''
       and (k.ts >= d7 - 1800 and k.ts < d7 or k.ts >= d0 - 1800 and k.ts < d0 or k.ts >= d1 - 1800 and k.ts < d1)
       and coalesce(k.pv_total, k.load_total, k.batt_chg_total, k.batt_dis_total, k.grid_in_total, k.grid_out_total) is not null
  ),
  -- a boundary block has every counter the inverter reads in that half hour
  bd as (
    select bk.sn,
           max(bk.ts) filter (where bk.side = 7 and ok) as t7,
           max(bk.ts) filter (where bk.side = 0 and ok) as t0,
           max(bk.ts) filter (where bk.side = 1 and ok) as t1
      from bk
      join (select sn, side, bool_or(pv_total is not null) as h1, bool_or(load_total is not null) as h2,
                   bool_or(batt_chg_total is not null) as h3, bool_or(batt_dis_total is not null) as h4,
                   bool_or(grid_in_total is not null) as h5, bool_or(grid_out_total is not null) as h6
              from bk group by sn, side) h using (sn, side)
     cross join lateral (select (bk.pv_total is not null or not h.h1) and (bk.load_total is not null or not h.h2)
                                and (bk.batt_chg_total is not null or not h.h3) and (bk.batt_dis_total is not null or not h.h4)
                                and (bk.grid_in_total is not null or not h.h5) and (bk.grid_out_total is not null or not h.h6) as ok) o
     group by bk.sn
  ),
  -- what the blocks count between the boundaries (no boundary: the day's own blocks), and how much of
  -- it each figure covers (a figure only counts the blocks it has watts in)
  b as (
    select x.sn, x.pv, x.load, x.batt_in, x.batt_out, x.gin, x.gout,
           x.c_pv / x.span as c_pv, x.c_load / x.span as c_load, x.c_batt / x.span as c_batt, x.c_grid / x.span as c_grid
      from (select k.sn, (max(w.hi) - max(w.lo))::real as span,
                   sum(k.pv_wh) / 1000 as pv, sum(k.load_wh) / 1000 as load,
                   sum(case when pos_out then k.batt_neg_wh else k.batt_pos_wh end) / 1000 as batt_in,
                   sum(case when pos_out then k.batt_pos_wh else k.batt_neg_wh end) / 1000 as batt_out,
                   sum(k.grid_pos_wh) / 1000 as gin, sum(k.grid_neg_wh) / 1000 as gout,
                   sum(k.covered_s) filter (where k.pv_wh is not null) as c_pv,
                   sum(k.covered_s) filter (where k.load_wh is not null) as c_load,
                   sum(k.covered_s) filter (where k.batt_pos_wh is not null) as c_batt,
                   sum(k.covered_s) filter (where k.grid_pos_wh is not null) as c_grid
              from (select s.sn, coalesce(bd.t0, d0 - 300) as lo, coalesce(bd.t1, d1 - 300) as hi
                      from (select distinct sn from plants.inverter_5m where plant_id = p_plant and ts >= d0 and ts < d1 and sn <> '') s
                      left join bd on bd.sn = s.sn) w
              join plants.inverter_5m k on k.plant_id = p_plant and k.sn = w.sn and k.ts > w.lo and k.ts <= w.hi
             group by k.sn) x
  ),
  -- the counters at the boundary blocks
  c as (
    select bd.sn, k0.pv_total as pv0, k1.pv_total as pv1, k0.load_total as ld0, k1.load_total as ld1,
           k0.batt_chg_total as ch0, k1.batt_chg_total as ch1, k0.batt_dis_total as ds0, k1.batt_dis_total as ds1,
           k0.grid_in_total as gi0, k1.grid_in_total as gi1, k0.grid_out_total as go0, k1.grid_out_total as go1
      from bd
      join plants.inverter_5m k0 on k0.plant_id = p_plant and k0.sn = bd.sn and k0.ts = bd.t0
      join plants.inverter_5m k1 on k1.plant_id = p_plant and k1.sn = bd.sn and k1.ts = bd.t1
  ),
  t as (
    select c.sn,
           case when c.pv1 >= c.pv0 then c.pv1 - c.pv0 end as pv, case when c.ld1 >= c.ld0 then c.ld1 - c.ld0 end as load,
           case when c.ch1 >= c.ch0 then c.ch1 - c.ch0 end as batt_in, case when c.ds1 >= c.ds0 then c.ds1 - c.ds0 end as batt_out,
           case when c.gi1 >= c.gi0 then c.gi1 - c.gi0 end as gin, case when c.go1 >= c.go0 then c.go1 - c.go0 end as gout
      from c
  ),
  -- a 5-minute logger's battery: the 7 days to p_day, the lifetime counters' rise between the
  -- boundary blocks; a counter that went back anywhere in the window (a reset) says nothing
  w7 as (
    select k.sn, k.ts, k.batt_pos_wh, k.batt_neg_wh, k.covered_s, k.batt_chg_total, k.batt_dis_total,
           k.ts = bd.t7 as first, k.ts = bd.t1 as last, (bd.t1 - bd.t7)::real as span,
           k.batt_chg_total < max(k.batt_chg_total) over (partition by k.sn order by k.ts rows between unbounded preceding and 1 preceding)
             or k.batt_dis_total < max(k.batt_dis_total) over (partition by k.sn order by k.ts rows between unbounded preceding and 1 preceding) as back
      from bd join plants.inverter_5m k on k.plant_id = p_plant and k.sn = bd.sn and k.ts >= bd.t7 and k.ts <= bd.t1
     where bd.sn in (select sn from slow)
  ),
  b7 as (
    select sn, sum(covered_s) filter (where batt_pos_wh is not null and not first) / max(span) as covered,
           sum(case when pos_out then batt_neg_wh else batt_pos_wh end) filter (where not first) / 1000 as batt_in,
           sum(case when pos_out then batt_pos_wh else batt_neg_wh end) filter (where not first) / 1000 as batt_out
      from w7 group by sn
  ),
  t7 as (
    select sn, max(batt_chg_total) filter (where last) - max(batt_chg_total) filter (where first) as batt_in,
           max(batt_dis_total) filter (where last) - max(batt_dis_total) filter (where first) as batt_out
      from w7 group by sn
    having not coalesce(bool_or(back), false)
  ),
  inv as (
    select b.sn, f.figure, f.ours, f.theirs, coalesce(f.covered, 0) as covered, 1 as days
      from b join t on t.sn = b.sn
     cross join lateral (values ('pv', b.pv, t.pv, b.c_pv), ('load', b.load, t.load, b.c_load),
                                ('batt_in', b.batt_in, t.batt_in, b.c_batt), ('batt_out', b.batt_out, t.batt_out, b.c_batt)) f(figure, ours, theirs, covered)
     where f.theirs is not null
       and not (f.figure like 'batt%' and b.sn in (select sn from slow))
    union all
    select b7.sn, f.figure, f.ours, f.theirs, coalesce(b7.covered, 0) as covered, 7
      from b7 join t7 on t7.sn = b7.sn
     cross join lateral (values ('batt_in', b7.batt_in, t7.batt_in), ('batt_out', b7.batt_out, t7.batt_out)) f(figure, ours, theirs)
     where f.theirs >= 0   -- a counter that went back (a reset) says nothing
  ),
  -- the plant's grid between the inverters' boundary blocks when they share them (else the day's
  -- blocks, and the plant's figures are not covered: counters and blocks would span different times)
  pw as (
    select case when x.same then x.lo else d0 - 300 end as lo, case when x.same then x.hi else d1 - 300 end as hi, x.same
      from (select coalesce(count(distinct bd.t0) = 1 and count(distinct bd.t1) = 1 and count(*) = count(bd.t0) and count(*) = count(bd.t1), false) as same,
                   min(bd.t0) as lo, min(bd.t1) as hi
              from b left join bd using (sn)) x
  ),
  p as (
    select case when bool_and(pw.same) then sum(k.covered_s) / (max(pw.hi) - max(pw.lo))::real else 0 end as covered, sum(k.bought_wh) / 1000 as bought, sum(k.sold_wh) / 1000 as sold
      from pw join plants.plant_5m k on k.plant_id = p_plant and k.ts > pw.lo and k.ts <= pw.hi
  ),
  pl as (
    -- the balance counts on the least covered of what it sums
    select '' as sn, f.figure, f.ours, f.theirs,
           case when f.figure = 'balance' then least(p.covered, (select min(least(
             -- a counter that moved with none of its watts read: none of it covered
             case when t.pv > 0 then coalesce(b.c_pv, 0) else b.c_pv end,
             case when t.load > 0 then coalesce(b.c_load, 0) else b.c_load end,
             case when coalesce(t.batt_in, 0) + coalesce(t.batt_out, 0) > 0 then coalesce(b.c_batt, 0) else b.c_batt end))
             from b left join t using (sn))) else p.covered end as covered,
           1 as days
      from p cross join lateral (values
        ('bought', p.bought, (select sum(gin) * scale from t having count(gin) > 0)),
        ('sold', p.sold, (select sum(gout) * scale from t having count(gout) > 0)),
        -- what went in less what came out: the inverters' losses, ours against the counters'
        ('balance', (select sum(pv) + sum(batt_out) - sum(load) - sum(batt_in) from b) + p.bought - p.sold,
                    (select sum(pv) + sum(batt_out) - sum(load) - sum(batt_in) + (sum(gin) - sum(gout)) * scale from t))) f(figure, ours, theirs)
     where p.covered > 0 and f.theirs is not null and f.ours is not null
       -- every inverter with blocks has its counters, or the plant's figures would compare all of
       -- ours with part of theirs
       and (select count(*) from b) = (select count(*) from t join b using (sn)
                                        where t.pv is not null and t.load is not null and t.batt_in is not null
                                          and t.batt_out is not null and t.gin is not null and t.gout is not null)
  )
  insert into plants.day_checks (plant_id, day, sn, figure, ours, theirs, covered, days, flagged)
  select p_plant, p_day, x.sn, x.figure, round(x.ours::numeric, 2), round(x.theirs::numeric, 2), round(x.covered::numeric, 3), x.days,
         -- a figure ours cannot measure (no battery watts) is kept, never flagged
         coalesce(x.covered >= 0.95 and abs(x.ours - x.theirs) > greatest(0.05 * case when x.figure = 'balance' then x.base else abs(x.theirs) end, 0.3), false)
    from (select inv.*, null::double precision as base from inv
          union all
          -- the balance's 5% is of everything that came in by the counters
          select pl.*, (select sum(pv) + sum(batt_out) + coalesce(sum(gin), 0) * scale from t) from pl) x;
  select count(*) into n from plants.day_checks where plant_id = p_plant and day = p_day and flagged;
  -- the admin alarm follows the newest day checked; a plant that never failed gets no row
  if not exists (select 1 from plants.day_checks where plant_id = p_plant and day > p_day)
     and (n > 0 or exists (select 1 from private.job_checks c where c.name = 'reading:' || p_plant)) then
    perform public.job_check_save(jsonb_build_array(jsonb_build_object(
      'name', 'reading:' || p_plant, 'failing', n > 0,
      'detail', (select jsonb_build_object('day', p_day) || coalesce(jsonb_object_agg(coalesce(nullif(d.sn, '') || ' ', '') || d.figure
                          || case when d.days > 1 then ' (' || d.days || ' days)' else '' end,
                          d.ours || ' vs ' || d.theirs), '{}')
                   from plants.day_checks d where d.plant_id = p_plant and d.day = p_day and d.flagged))));
  end if;
  return n;
end $function$;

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
begin
  if to_regclass('pg_temp._rd') is not null then drop table _rd; end if;
  if to_regclass('pg_temp._st') is not null then drop table _st; end if;

  create temp table _rd on commit drop as
    select * from jsonb_populate_recordset(null::public.readings, coalesce(p_readings, '[]'::jsonb))
     where plant_id is not null;
  delete from public.readings r using _rd where r.ts = p_ts and r.ts = _rd.ts and r.sn = _rd.sn;
  insert into public.readings select * from _rd on conflict do nothing;
  select count(*) into n_readings from _rd;

  create temp table _st on commit drop as
    select * from jsonb_populate_recordset(null::public.strings, coalesce(p_strings, '[]'::jsonb))
     where plant_id is not null;
  -- Remember every input that has ever produced, and how many inputs each inverter
  -- reports (0061). An input that has never produced is not wired to anything: its
  -- all-zero row is dropped rather than stored every minute. An input that has
  -- produced keeps every row, zeros included, so a string that dies still shows.
  update private.meta m
     set used_strings = (select array_agg(distinct x order by x)
                           from unnest(m.used_strings || array(
                             select t.no from _st t
                              where t.sn = m.sn and private.string_live(t.volt_v, t.current_a, t.power_w, t.today_kwh))) x)
   where exists (select 1 from _st t
                  where t.sn = m.sn and not (t.no = any(m.used_strings))
                    and private.string_live(t.volt_v, t.current_a, t.power_w, t.today_kwh));
  update private.meta m set string_slots = c.n
    from (select sn, count(*)::int as n from _st group by sn) c
   where m.sn = c.sn and m.string_slots is distinct from c.n;
  delete from _st t
   where not private.string_live(t.volt_v, t.current_a, t.power_w, t.today_kwh)
     and not exists (select 1 from plants.meta_info m where m.sn = t.sn and t.no = any(m.used_strings));
  delete from public.strings s using _st where s.ts = p_ts and s.ts = _st.ts and s.sn = _st.sn and s.no = _st.no;
  insert into public.strings select * from _st on conflict do nothing;
  select count(*) into n_strings from _st;


  for a in
    select (r->>'plant_id')::bigint as plant_id,
           nullif(r->>'pv_w',   '')::int as pv_w,
           nullif(r->>'load_w', '')::int as load_w,
           nullif(r->>'batt_w', '')::int as batt_w,
           nullif(r->>'grid_w', '')::int as grid_w,
           nullif(r->>'soc',    '')::int as soc,
           coalesce((r->>'partial')::boolean, false) as partial
      from jsonb_array_elements(coalesce(p_agg, '[]'::jsonb)) r
     where r->>'plant_id' is not null
  loop
    plant_list := plant_list || a.plant_id;

    select max(ts) into prev_ts from public.agg_minute where plant_id = a.plant_id;
    if prev_ts is not null and p_ts - prev_ts > 90 then
      insert into private.gaps (plant_id, from_ts, to_ts) values (a.plant_id, prev_ts, p_ts)
      on conflict (plant_id, from_ts) do nothing;
      gaps := gaps || a.plant_id;
      -- SOLAR-378: a hole over 10 minutes is refilled by History (SOLAR-686 H11).
      if p_ts - prev_ts > 600 then
        perform history.gap_queue(a.plant_id, prev_ts, p_ts);
      end if;
    end if;

    insert into public.agg_minute (plant_id, ts, pv_w, load_w, batt_w, grid_w, soc, source)
    values (a.plant_id, p_ts, a.pv_w, a.load_w, a.batt_w, a.grid_w, a.soc,
            case when a.partial then 'poller_partial' else 'poller' end)
    on conflict (plant_id, ts) do nothing;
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
       from (select distinct r.plant_id from _rd r order by 1) x
      -- the inverters in this save only: a replaced one that never reports again refreshes nothing
      where exists (select 1 from _rd i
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
             from _rd r group by r.plant_id order by r.plant_id loop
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
