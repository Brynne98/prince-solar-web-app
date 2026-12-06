-- SOLAR-790 plan 3b: public.agg_minute stops being written, so it can go (plan 2).
--   the plant feed's minutes (a history day's refill where no inverter's own history came) go to
--     plants.feed_minute, kept as long as the raw readings (private.rollup_old_days drops them):
--     plants.blocks_build reads them there to make the feed's rest blocks, as it read agg_minute's
--     'plantfeed' rows. The last 8 days' are copied over.
--   the writers stop: public.poll_commit (its minute row; the gap check now reads the raw readings,
--     past their 8 days the newest live block), the day step's minutes from the inverters' history
--     (history.bank_minutes takes the feed's only; public.q_insert_recovered(_v2) go),
--     private.agg_minute_rollup (and its job) and rollup_old_days' waits on it, batt_sign_detect's
--     agg flips. poll_commit_v2 takes its plants from the readings, not p_agg (kept, not read).
--   history coverage on blocks: a 5-minute slot is there when any inverter has a block in it, or the
--     plant's own (sn ''): history.missing, check_queue, floor_ts, ready, progress, start;
--     billing.has_history. An inverter's own holes stay history.block_gap's (5%).
--   public.q_day_agg (the feed's scale) from the blocks (plants.block_slots), definer, service_role only.
--   the readers of agg_minute owned by SOLAR-839 move to the raw readings: plants.login_word,
--     public.email_sweep, api_health, api_overview.
--   history_delete_run still deletes agg_minute and agg_5m: their old rows stay until plan 2 drops them.
-- Going back: the functions as in the migrations before this one (q_day_agg's old signature,
-- q_insert_recovered(_v2), agg_minute_rollup and its job included); plants.feed_minute can stay.

begin;
set local lock_timeout = '5s';

drop function if exists public.q_day_agg(bigint, date, text, boolean);
drop function if exists public.q_insert_recovered_v2(bigint, bigint, jsonb, text, timestamp with time zone);
drop function if exists public.q_insert_recovered(bigint, jsonb, text);
drop function if exists private.agg_minute_rollup(integer);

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
  -- SOLAR-790 plan 3b: only the plant feed's minutes are banked (the inverters' own history goes to
  -- their blocks, history.bank_extras and build_day); public.agg_minute is no longer written. A day
  -- step of the edge function from before (deployed after the database) still sends its spine as
  -- 'invhistory': taken as nothing, so its step goes on
  if p_source = 'invhistory' then return 0; end if;
  if p_source is distinct from 'plantfeed' then
    raise exception 'history.bank_minutes: unknown source %', p_source;
  end if;
  -- the plant feed's minutes (plant sums, + = charging): kept as long as the raw readings
  -- (private.rollup_old_days drops them), the input of their blocks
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
  if n > 0 then
    -- a build holds the plant's locks for well under a second; the 5 s only spares a slow one a refill's retry
    perform set_config('lock_timeout', '5s', true);
    -- the plant feed's minutes are plant sums: their blocks, where no inverter's own covers them (SOLAR-790)
    perform plants.minute_blocks(pl, (select min((r->>'ts')::bigint) from jsonb_array_elements(p_rows) r),
                                     (select max((r->>'ts')::bigint) from jsonb_array_elements(p_rows) r) + 1);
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
  t_key timestamptz; slow_ms integer := 0; slow_part text; busy boolean; have boolean;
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
          end if;
          if not have then
            null;   -- another run dropped it
          elsif not private.rollup_part_ok(pr.part_oid, pr.part_name, pr.parent, pr.lo, pr.hi) then
            if to_regclass(format('public.%I', pr.part_name)) is not null then
              raise exception 'rollup_old_days: % replaced after part of it was rolled up; check its 5-minute rows, then delete its rollup_progress row',
                pr.part_name;
            end if;
            delete from private.rollup_progress where part_oid = pr.part_oid;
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

  if exists (select 1 from private.rollup_progress g where g.created_at < now() - interval '24 hours') then
    raise exception 'rollup_old_days: % waiting over 24 h, not yet rolled up and dropped',
      (select string_agg(g.part_name, ', ' order by g.lo, g.parent) from private.rollup_progress g
        where g.created_at < now() - interval '24 hours');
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


  -- SOLAR-790 plan 3b: p_agg is not read (public.agg_minute is no longer written); the plants are
  -- those with a reading saved
  for a in
    select distinct r.plant_id from _rd r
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


CREATE OR REPLACE FUNCTION public.poll_commit_v2(p_versions jsonb, p_account uuid, p_ts bigint, p_readings jsonb, p_strings jsonb, p_agg jsonb, p_meta jsonb, p_inverters jsonb, p_access text, p_expires bigint, p_at timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_temp'
AS $function$
declare
  ok bigint[];
  out jsonb;
  pl record;
begin
  if not billing.is_live() then
    return public.poll_commit(p_account, p_ts, p_readings, p_strings, p_agg, p_meta, p_inverters, p_access, p_expires);
  end if;
  -- SOLAR-688: every save names the login it read through
  if p_account is null then raise exception 'poll_commit_v2: no login' using errcode = '22023'; end if;
  perform pg_advisory_xact_lock(1, hashtext(p_account::text));
  for pl in select bp.id, (select f.history_purged_at from billing.plant_facts f where f.plant = bp.id) is not null as purged from plants.plant_info bp
             where bp.id in (select k::bigint from jsonb_object_keys(coalesce(p_versions, '{}')) k)
             order by bp.id loop
    if pl.purged then
      perform 1 from plants.plant_info where id = pl.id for no key update;
    else
      perform 1 from plants.plant_info where id = pl.id for share;
    end if;
  end loop;
  -- R20: the database's clock, after the locks; SOLAR-688: and this login still a route to each plant
  ok := billing.write_allowed(p_versions, greatest(p_at, clock_timestamp()), p_account);
  -- the token is saved whatever happens to the readings: the fetch may have refreshed it
  perform set_config('billing.guarded', 'on', true);
  out := public.poll_commit(p_account, p_ts, billing.only_plants(p_readings, ok), billing.only_plants(p_strings, ok),
                            billing.only_plants(p_agg, ok), billing.only_plants(p_meta, ok),
                            -- a refused plant's inverters keep their login (SOLAR-688)
                            (select coalesce(jsonb_agg(e), '[]'::jsonb) from jsonb_array_elements(coalesce(p_inverters, '[]'::jsonb)) e
                              where nullif(e->>'plant_id', '') is null or not (coalesce(p_versions, '{}') ? (e->>'plant_id'))
                                 or (e->>'plant_id')::bigint = any (ok)),
                            p_access, p_expires);
  perform set_config('billing.guarded', 'off', true);
  -- new readings on a deleted plant: it has history again, so the delete date and "History
  -- deleted" go
  update billing.plant_facts set history_purged_at = null
   where history_purged_at is not null and plant = any (ok)
     and plant in (select (e->>'plant_id')::bigint from jsonb_array_elements(coalesce(p_readings, '[]'::jsonb)) e);
  -- each plant's answer, built from what was just saved (SOLAR-705), the trends left to the job.
  -- SOLAR-771: never waits for another build of it (the job's with trends took 12-22 s at times):
  -- the save timed out and the minute's readings were lost. Busy, the plant is due now instead: the
  -- job's next minute builds it from all saved readings (plants.now_save keeps this due time).
  -- The plants with a reading saved (p_agg is not read since SOLAR-790 plan 3b)
  for pl in select distinct (e->>'plant_id')::bigint as id
              from jsonb_array_elements(coalesce(billing.only_plants(p_readings, ok), '[]'::jsonb)) e order by 1 loop
    if pg_try_advisory_xact_lock(hashtext('plants.now'), hashtext(pl.id::text)) then
      perform plants.now_save(pl.id, now(), false, false);
    else
      -- the mark never waits either: a row held by a build's last write is skipped (that build
      -- commits at once; the next minute's save builds it again)
      update plants.now set due_at = least(due_at, now())
       where plant = (select x.plant from plants.now x where x.plant = pl.id for update skip locked);
    end if;
  end loop;
  return out || jsonb_build_object('refused', to_jsonb(array(
    select k::bigint from jsonb_object_keys(coalesce(p_versions, '{}')) k where k::bigint <> all (ok) order by 1)));
end $function$;


CREATE OR REPLACE FUNCTION history.missing(p_id bigint, p_at timestamp with time zone DEFAULT now())
 RETURNS TABLE(ts bigint)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  with d as (select x.plant, x.day, x.import, plants.tz(x.plant) tz from history.days x where x.id = p_id),
  b as (
    select d.plant,
           case when d.import is null then greatest(public.day_start_epoch_tz(d.day, d.tz), (ceil(history.floor_ts(d.plant) / 60.0) * 60)::bigint)
                else public.day_start_epoch_tz(d.day, d.tz) end as lo,
           least(public.day_start_epoch_tz(d.day + 1, d.tz), extract(epoch from p_at)::bigint - 600) as hi
      from d)
  select g from b, generate_series(b.lo, b.hi - 60, 60) g
   where b.hi > b.lo and b.lo is not null
     -- SOLAR-790 plan 3b: a minute is held when its 5-minute slot has a block of any inverter, or the
     -- plant's own (sn ''): the day step fills the rest. An inverter's holes in a slot others cover are
     -- history.block_gap's (history.check_queue)
     and not exists (select 1 from plants.inverter_5m k where k.plant_id = b.plant and k.ts = g - g % 300 and k.covered_s > 0)
   order by g
$function$;


CREATE OR REPLACE FUNCTION history.check_queue(p_at timestamp with time zone DEFAULT now(), p_budget interval DEFAULT '00:00:04'::interval)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
-- Every read plant's last 14 days: a day with a 5-minute slot no block covers, or a hole in an
-- inverter's blocks (SOLAR-790, history.block_gap), is queued for the day step, which fills both; so is
-- yesterday when its temperatures are missing (one call per inverter). Up to 10 minutes ago, from the
-- plant's first block (history.floor_ts), which bounds the window: no block is older, so a quarter hour cut by it counts whole.
-- A whole past day over 7 days old found with every slot and no block gap is remembered
-- (history.minute_days, by its exact bounds, so a changed time zone counts again) and not checked again:
-- its blocks go only by a history delete (which clears it too), and only gain once the raw readings'
-- 7 days are past.
-- SOLAR-813 (2): the days are checked one at a time, newest first per plant, each remembered as found
-- (a day to queue is queued after the loop, SOLAR-815 below), and the check stops after p_budget: the caller's 8 s statement limit cancelled the whole
-- pass (and so every remembered day with it) while the first run had all 14 days of every plant to
-- check. What is left is checked by the next run. left: the days not reached (or whose row was locked).
-- A day already queued is not checked: the day step fills it. Plants come in an order that changes every
-- hour, so with many plants a cut run doesn't leave the same ones out every time.
declare
  t0 timestamptz := clock_timestamp();
  now_ts bigint := extract(epoch from p_at)::bigint;
  hi_all bigint := ((extract(epoch from p_at)::bigint - 600) / 60) * 60;
  lt text := current_setting('lock_timeout'); queued int := 0; given_up int := 0; cur bigint; can_keep boolean; n_left int := 0; n_done int := 0; dd record; gap boolean; have bigint;
  gp bigint[] := '{}'; gd date[] := '{}'; qr record; tried boolean := false;
begin
  -- a lock held by a day step or history.start is waited on 0.5 s at most, then that day is left for
  -- the next run: a wait must not run the pass into the caller's 8 s limit (which loses all of it)
  perform set_config('lock_timeout', '500ms', true);
  for dd in
    with pz as materialized (
      select r.p, plants.tz(r.p) as tz, (p_at at time zone plants.tz(r.p))::date as today, history.floor_ts(r.p) as fl,
             coalesce((select i.brand = 'mock' from plants.plant_info i where i.id = r.p), false) as mock
        from (select distinct x.plant as p from billing.reading_routes(p_at) x) r),
    pd as materialized (
      select pz.p, pz.tz, pz.mock, g.d, pz.today,
             greatest(public.day_start_epoch_tz(g.d, pz.tz), (ceil(pz.fl / 60.0) * 60)::bigint) as lo,
             least(public.day_start_epoch_tz(g.d + 1, pz.tz), hi_all) as hi
        from pz cross join lateral (select pz.today - x as d from generate_series(0, 13) x) g
       where pz.fl is not null),
    todo as materialized (
      select pd.* from pd
       where pd.hi > pd.lo and not exists (select 1 from history.minute_days m where m.plant_id = pd.p and m.day_start = pd.lo and m.day_end = pd.hi)
         -- a day already queued is not checked again: the day step fills it
         and not exists (select 1 from history.days q where q.plant = pd.p and q.day = pd.d and q.kind = 'minutes' and q.status = 'queued'))
    select todo.p, todo.d, todo.lo, todo.hi,
           -- a whole past day (not cut by the first minute or by now)
           todo.lo = public.day_start_epoch_tz(todo.d, todo.tz) and todo.hi = public.day_start_epoch_tz(todo.d + 1, todo.tz)
           -- and out of the raw readings' 7 days, where a rebuild may only add to its blocks (plants.blocks_build):
           -- inside them a rebuild can shorten them (a changed hold), so the day is checked again each run
           and todo.hi <= now_ts - 7 * 86400 as whole,
           todo.d = todo.today - 1 as yday
      from todo
     -- real plants before test (mock) plants (SOLAR-832: at 04:06 on 6 Dec the four test plants came first
     -- and no real plant was reached); then plants in an order that changes every hour, so with many plants
     -- a cut run never leaves the same ones out each time; newest day first per plant
     order by todo.mock, md5(todo.p::text || ':' || (now_ts / 3600)::text), todo.p, todo.d desc
  loop
    -- at least one day a run, so a slow start never stops all progress
    if n_done > 0 and clock_timestamp() - t0 > p_budget then n_left := n_left + 1; continue; end if;
    n_done := n_done + 1;
    -- a day step building this plant's blocks (history.build_day) clears its marks when done: a mark
    -- judged on the old blocks must not land after that, so a plant being built is not marked this run
    if cur is distinct from dd.p then
      cur := dd.p;
      can_keep := pg_try_advisory_xact_lock(hashtext('history.minute_days'), hashtext(dd.p::text));
    end if;
    -- the day's 5-minute slots with a block of any inverter, or the plant's own (SOLAR-790 plan 3b;
    -- an inverter's holes in a slot others cover are history.block_gap's): every slot that [lo, hi)
    -- touches, counted and expected over the same slots, so a slot cut by the first block or by
    -- 10 minutes ago counts whole and a filled slot past either end never stands in for a hole. One
    -- index range a day, inside the budget
    select count(distinct k.ts) into have from plants.inverter_5m k
     where k.plant_id = dd.p and k.ts >= dd.lo - dd.lo % 300 and k.ts < (dd.hi + 299) / 300 * 300 and k.covered_s > 0;
    gap := have < (dd.hi + 299) / 300 - dd.lo / 300 or history.block_gap(dd.p, dd.d, p_at)
           -- yesterday's temperatures: the same day step brings them (one call per inverter, SOLAR-790)
           or (dd.yday and not history.has_extras(dd.p, dd.d));
    if gap then
      -- queued after the loop, in the one lock order (below)
      gp := gp || dd.p; gd := gd || dd.d;
    elsif dd.whole and can_keep then
      insert into history.minute_days (plant_id, day_start, day_end) values (dd.p, dd.lo, dd.hi) on conflict do nothing;
    end if;
  end loop;
  -- SOLAR-815: the queue's rows are locked in one order by every writer: plant id up, then newest day
  -- first (history.start, history.gap_queue, billing.request_history), so two writers never each hold
  -- a row the other waits on. The days found above (in the hourly plant order) are queued here, and the
  -- days that left the 14-day window are given up, in that order. A row still locked after 0.5 s
  -- (queueing) or 0.1 s (giving up) is left for the next run, as is all of it past the budget + 2 s.
  for qr in
    select u.p, u.d, null::bigint as id from unnest(gp, gd) u(p, d)
    union all
    select x.plant, x.day, x.id from history.days x
     where clock_timestamp() - t0 < p_budget + interval '1 s'
       and x.status = 'queued' and x.why in ('gap', 'check')
       and x.day < (p_at at time zone plants.tz(x.plant))::date - 13
       and (x.claimed_until is null or x.claimed_until <= p_at)
     order by 1, 2 desc
  loop
    -- the first day found is always tried, so a slow check never stops all progress
    if clock_timestamp() - t0 > p_budget + interval '2 s' and not (qr.id is null and not tried) then
      if qr.id is null then n_left := n_left + 1; end if;
      continue;
    end if;
    begin
      if qr.id is null then
        tried := true;
        perform set_config('lock_timeout', '500ms', true);
        insert into history.days (plant, day, kind, why, due_at) values (qr.p, qr.d, 'minutes', 'check', p_at)
        on conflict (plant, day, kind) where status = 'queued' do nothing;
        queued := queued + 1;
      else
        perform set_config('lock_timeout', '100ms', true);
        update history.days x set status = 'given_up', note = 'left the 14-day window', closed_at = p_at,
                                  claim = null, claimed_until = null
         where x.id = qr.id and x.status = 'queued' and x.why in ('gap', 'check') and (x.claimed_until is null or x.claimed_until <= p_at);
        if found then given_up := given_up + 1; end if;
      end if;
    exception when lock_not_available then
      if qr.id is null then n_left := n_left + 1; end if;
    end;
  end loop;
  -- house-keeping only while time is left (a run cut by its budget leaves it to the next), each lock
  -- waited on 0.1 s at most: past the 8 s limit the whole run is lost
  perform set_config('lock_timeout', '100ms', true);
  if clock_timestamp() - t0 < p_budget + interval '1 s' then
  begin
    -- out of the 14 days
    delete from history.minute_days m where m.day_end < now_ts - 15 * 86400;
    perform history.clean(p_at);
  exception when lock_not_available then null;
  end;
  end if;
  perform set_config('lock_timeout', lt, true);
  return jsonb_build_object('minute_days', queued, 'given_up', given_up, 'left', n_left);
end $function$;


CREATE OR REPLACE FUNCTION history.floor_ts(p_plant bigint)
 RETURNS bigint
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- the plant's first block with time in it, any inverter's or the plant's own (SOLAR-790 plan 3b)
  select least((select min(k.ts) from plants.inverter_5m k where k.plant_id = p_plant and k.covered_s > 0),
               (select public.day_start_epoch_tz(min(i.floor_day), plants.tz(p_plant))
                  from history.imports i where i.plant = p_plant and i.status <> 'stopped'))
$function$;


CREATE OR REPLACE FUNCTION history.ready(p_plant bigint)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- a plant read before: a block with time in it (SOLAR-790 plan 3b)
  select exists (select 1 from history.imports i where i.plant = p_plant and i.status = 'done')
      or (not exists (select 1 from history.imports i where i.plant = p_plant and i.status = 'open')
          and exists (select 1 from plants.inverter_5m k where k.plant_id = p_plant and k.covered_s > 0))
$function$;


CREATE OR REPLACE FUNCTION history.progress(p_plant bigint)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  with i as (select x.* from history.imports x where x.plant = p_plant and x.status = 'open'),
  q as (select d.kind, count(*) as total, count(*) filter (where d.status = 'queued') as todo,
               max(d.day) filter (where d.status = 'queued') as top
          from history.days d join i on d.import = i.id group by d.kind),
  s as (select public.today_tz(plants.tz(p_plant)) as today, plants.tz(p_plant) as tz)
  select jsonb_build_object(
    'fetching', exists (select 1 from i),
    'percent', case when exists (select 1 from i)
                    then floor(100.0 * coalesce(sum(q.total - q.todo), 0) / greatest(coalesce(sum(q.total), 0), 1))::int end,
    'floor', (select i.floor_day from i),
    'minutesTo', (select q.top from q where q.kind = 'minutes'),
    -- the day step brings a day's temperatures with its minutes (SOLAR-790)
    'extrasTo', (select q.top from q where q.kind = 'minutes'),
    'days', case when exists (select 1 from i) then
              (select count(*) from s, generate_series(0, history.days_back() - 1) g(n)
                -- a day with a block with time in it (SOLAR-790 plan 3b)
                where exists (select 1 from plants.inverter_5m k
                               where k.plant_id = p_plant and k.covered_s > 0
                                 and k.ts >= public.day_start_epoch_tz(s.today - g.n, s.tz)
                                 and k.ts <  public.day_start_epoch_tz(s.today - g.n + 1, s.tz)))
            else history.days_back() end,
    'window', history.days_back())
  from q
$function$;


CREATE OR REPLACE FUNCTION history.start(p_plant bigint, p_account uuid, p_reason text, p_pace_s integer DEFAULT 0, p_fetch_no integer DEFAULT 0, p_at timestamp with time zone DEFAULT now())
 RETURNS bigint
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  accs uuid[];
  imp bigint;
  tz text := plants.tz(p_plant);
  top date;
  n int := history.days_back();
  gone timestamptz;
  want text[];
begin
  if p_reason not in ('link', 'restart', 'switch') then
    raise exception 'history.start: unknown reason %', p_reason;
  end if;
  if private.history_deleting(p_plant) then return null; end if;
  if p_account is null then
    accs := array(select distinct r.account from billing.reading_routes(p_at) r where r.plant = p_plant order by 1);
  elsif billing.holds_plant(p_account, p_plant, p_at) then
    accs := array[p_account];
  end if;
  if coalesce(cardinality(accs), 0) = 0 then return null; end if;
  top := (p_at at time zone tz)::date - 1;

  select i.id into imp from history.imports i where i.plant = p_plant and i.status = 'open' for update;
  if imp is null then
    -- the kWh totals back to the first year (H2), queued whether or not a day is left below
    insert into history.totals as t (plant, full_sweep, due_at) values (p_plant, true, p_at)
    on conflict (plant) do update set full_sweep = true, due_at = least(t.due_at, excluded.due_at);
    -- a day already fetched in full is not asked for again (SOLAR-780): a second account turning
    -- the plant on found every day there and fetched all 60 anew. Only an import's done row
    -- counts: it asked for the whole day (history.missing); a gap or check row may have asked for
    -- part of it. Done rows live 7 days (history.clean); one closed before the plant's history
    -- was last deleted does not count, nor a day that holds no reading (the cloud may have had
    -- none then and send it later). Nothing left to fetch: no import, so no "Loading history".
    gone := (select max(l.at) from private.history_delete_log l where l.plant_id = p_plant);
    want := array(select (top - g)::text || ':' || x.k
                    from generate_series(0, n - 1) g cross join (values ('minutes')) x(k)
                   where not exists (select 1 from history.days d
                                      where d.plant = p_plant and d.day = top - g and d.kind = x.k
                                        and d.status = 'done' and not d.grid_only and d.import is not null
                                        and d.closed_at > coalesce(gone, '-infinity'))
                     -- (or with no block with time in it: SOLAR-790 plan 3b)
                     or not exists (select 1 from plants.inverter_5m k
                                     where k.plant_id = p_plant and k.covered_s > 0
                                       and k.ts >= public.day_start_epoch_tz(top - g, tz)
                                       and k.ts <  public.day_start_epoch_tz(top - g + 1, tz)));
    if cardinality(want) = 0 then return null; end if;
    insert into history.imports (plant, reason, requested_at, floor_day, top_day)
    values (p_plant, p_reason, p_at, top - (n - 1), top) returning id into imp;
    -- newest first (H5): the walk orders by day; a gap or check row already open joins the import
    insert into history.days as d (plant, import, day, kind, why, due_at)
    select p_plant, imp, split_part(w, ':', 1)::date, split_part(w, ':', 2), 'import', p_at
      from unnest(want) w
     -- newest day first, the queue's one lock order (SOLAR-815, history.check_queue)
     order by split_part(w, ':', 1)::date desc
    on conflict (plant, day, kind) where status = 'queued'
    do update set import = excluded.import, why = 'import', grid_only = false;
  end if;
  insert into history.import_accounts as a (import, account, reason, pace_s, fetch_no, requested_at)
  select imp, x, p_reason, greatest(coalesce(p_pace_s, 0), 0), coalesce(p_fetch_no, 0), p_at from unnest(accs) x
  on conflict (import, account) do update
     set reason = excluded.reason, pace_s = excluded.pace_s, fetch_no = excluded.fetch_no,
         requested_at = excluded.requested_at, left_at = null;
  -- the fastest account on it sets the pace (H3): one at full speed brings the next step in now
  if coalesce(p_pace_s, 0) = 0 then
    update history.imports set next_at = least(next_at, p_at) where id = imp and started_at is not null;
  end if;
  return imp;
end $function$;


CREATE OR REPLACE FUNCTION billing.has_history(p_plant bigint)
 RETURNS boolean
 LANGUAGE plpgsql
 STABLE
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
begin
  if p_plant is null then return false; end if;
  -- the tables keyed on the plant first; readings last, a probe of each day table (SOLAR-745)
  -- (the blocks: SOLAR-790 plan 3b; the plant's old minutes became blocks)
  if exists (select 1 from plants.inverter_5m where plant_id = p_plant)
     or exists (select 1 from public.plant_energy where plant_id = p_plant)
     or exists (select 1 from public.inverter_history where plant_id = p_plant) then
    return true;
  end if;
  return plants.has_reading(p_plant);
end $function$;


CREATE OR REPLACE FUNCTION public.q_day_agg(p_plant bigint, p_day date, p_source text DEFAULT NULL::text)
 RETURNS TABLE(hm text, pv_w numeric, load_w numeric, batt_w numeric, grid_w numeric, soc numeric)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- a day's 5-minute slots from the blocks (plants.block_slots; SOLAR-790 plan 3b), battery + = charging:
  -- the history day step scales the plant feed against them. p_source 'poller': only the slots read
  -- live (in part), not those of the brand's history alone, and only those where every inverter the
  -- plant has (plants.block_inverters) has a block: one inverter alone would scale the feed down.
  -- The plant's day: 23 h at a clock change; a 25 h day keeps its first 24 (SOLAR-794)
  with z as (select plants.tz(p_plant) as tz),
  b as (select z.tz, x.lo, least(public.day_start_epoch_tz(p_day + 1, z.tz), x.lo + 86400) as hi
          from z, lateral (select public.day_start_epoch_tz(p_day, z.tz) as lo) x)
  select to_char(public.local_ts_tz(s.ts, b.tz), 'HH24:MI'),
         round(s.pv_w::numeric), round(s.load_w::numeric), round(s.batt_w::numeric),
         round(s.grid_w::numeric), round(s.soc::numeric)
    from b, plants.block_slots(p_plant, b.lo, b.hi) s
   where p_source is distinct from 'poller'
      or (not s.est
          and not exists (select 1 from plants.block_inverters(p_plant, s.ts, s.ts + 300) i
                           where not exists (select 1 from plants.inverter_5m k
                                              where k.plant_id = p_plant and k.ts = s.ts and k.sn = i.sn and k.covered_s > 0)))
   order by s.ts
$function$;


CREATE OR REPLACE FUNCTION public.batt_sign_detect(p_plant bigint, p_default text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
declare
  cur      record;
  votes_c  int;
  votes_d  int;
  detected text;
  used     text;
  since    bigint;
  n_read   int := 0;
  n_r5     int := 0;
begin
  -- the nightly rollup is working: decide on a later poll (SOLAR-651). First, before
  -- the vote reads readings, so this never waits for the key holding a table lock.
  if not pg_try_advisory_xact_lock_shared(8, 651) then
    return jsonb_build_object('plant', p_plant, 'skipped', 'rollup busy');
  end if;
  select batt_positive_means, batt_sign_source, batt_sign_updated_at into cur
    from public.plant_config where plant_id = p_plant;
  if cur.batt_sign_source = 'user' then
    return jsonb_build_object('plant', p_plant, 'skipped', 'user override');
  end if;

  -- Half an hour apart, same inverter, real (not carried) rows, battery working
  -- hard enough that SoC must move a whole percent, and power keeping one sign
  -- for the whole window. (A 26 kWh pack at 900 W moves ~0.6 %/10 min, which an
  -- integer SoC cannot show; 30 min is the shortest window that always can.)
  -- By time, not by row: a 5-minute uploader has a real row every ~5 min, so the row 30 back
  -- was ~150 min back and never voted (SOLAR-786). The earlier row: the newest 28-35 min back;
  -- the power's sign must not change from that row on (k counts each inverter's sign changes),
  -- and the span needs 3 real rows with no gap over the inverter's hold after that row (hold_s;
  -- loggers upload every 1, 2, 5, 10 minutes or other; g counts each inverter's gaps over its hold,
  -- so a gap before the earlier row doesn't count), so samples with an unseen stretch between them
  -- don't vote.
  with r0 as (
    select sn, ts, batt_soc, batt_power_w,
           sign(batt_power_w) is distinct from lag(sign(batt_power_w)) over (partition by sn order by ts) as ch,
           ts - lag(ts) over (partition by sn order by ts) as gap
      from public.readings
     where plant_id = p_plant
       and ts > extract(epoch from now())::bigint - 86400
       and not carried
       and batt_soc between 1 and 100
       and batt_power_w is not null
  ),
  pace as (select u.sn, u.hold_s as hold from private.hold_s(p_plant, extract(epoch from now())::bigint, 'live') u),
  r1 as (
    select r0.sn, r0.ts, r0.batt_soc, r0.batt_power_w,
           count(*) filter (where r0.ch) over (partition by r0.sn order by r0.ts rows unbounded preceding) as k,
           count(*) filter (where r0.gap > coalesce(p.hold, 360)) over (partition by r0.sn order by r0.ts rows unbounded preceding) as g
      from r0 left join pace p on p.sn = r0.sn
  ),
  r as (
    select sn, ts, batt_soc, batt_power_w, k, g,
           last_value(batt_soc) over b as soc0,
           last_value(ts)       over b as ts0,
           last_value(k)        over b as k0,
           last_value(g)        over b as g0,
           count(*)             over w as n_span
      from r1
    window b as (partition by sn order by ts range between 2100 preceding and 1700 preceding),
           w as (partition by sn order by ts range between 2100 preceding and current row)
  ),
  v as (
    select case when batt_power_w > 0 and batt_soc > soc0 then 'charging'
                when batt_power_w < 0 and batt_soc < soc0 then 'charging'
                when batt_power_w > 0 and batt_soc < soc0 then 'discharging'
                when batt_power_w < 0 and batt_soc > soc0 then 'discharging' end as vote
      from r
     where ts0 is not null and ts - ts0 between 1700 and 2100
       and abs(batt_power_w) >= 200 and k = k0 and n_span >= 3 and g = g0
       and abs(batt_soc - soc0) >= 1
  )
  select count(*) filter (where vote = 'charging'), count(*) filter (where vote = 'discharging')
    into votes_c, votes_d from v where vote is not null;

  if votes_c + votes_d < 6 then
    return jsonb_build_object('plant', p_plant, 'votes', jsonb_build_object('charging', votes_c, 'discharging', votes_d), 'decided', false);
  end if;
  if votes_c >= 9 * votes_d then detected := 'charging';
  elsif votes_d >= 9 * votes_c then detected := 'discharging';
  else
    return jsonb_build_object('plant', p_plant, 'votes', jsonb_build_object('charging', votes_c, 'discharging', votes_d), 'decided', false, 'reason', 'split');
  end if;

  -- What the poller has been assuming for rows since the last decision.
  used := coalesce(cur.batt_positive_means, p_default);
  since := coalesce(extract(epoch from cur.batt_sign_updated_at)::bigint, 0);

  if detected is distinct from used then
    update public.readings set batt_w = -batt_w
     where plant_id = p_plant and ts >= since and batt_w is not null;
    get diagnostics n_read = row_count;
    -- raw days the rollup already started hold 5-minute rows of the old sign: redo this plant
    update private.rollup_progress
       set redo = array(select distinct unnest(redo || p_plant))
     where parent = 'readings' and next_ts > lo and since < hi;
    -- (public.agg_minute and agg_5m are no longer written or read: SOLAR-790 plan 3b)
    -- days already rolled up, raw rows gone, hold the old sign too (SOLAR-786): their 5-minute
    -- rows turn round. Only a slot with no raw row left: a day still raw is redone above.
    update public.readings_5m f
       set batt_w_avg = -f.batt_w_avg, batt_w_min = -f.batt_w_max, batt_w_max = -f.batt_w_min,
           batt_pos_w_avg = f.batt_neg_w_avg, batt_neg_w_avg = f.batt_pos_w_avg
     where f.plant_id = p_plant and f.ts >= since
       and not exists (select 1 from public.readings x
                        where x.plant_id = p_plant and x.sn = f.sn and x.ts >= f.ts and x.ts < f.ts + 300);
    get diagnostics n_r5 = row_count;
  end if;

  update public.plant_config
     set batt_positive_means = detected, batt_sign_source = 'detected', batt_sign_updated_at = now()
   where plant_id = p_plant;

  return jsonb_build_object('plant', p_plant, 'detected', detected, 'was', used,
                            'votes', jsonb_build_object('charging', votes_c, 'discharging', votes_d),
                            'flipped', jsonb_build_object('readings', n_read, 'readings_5m', n_r5),
                            'decided', true);
end $function$;


CREATE OR REPLACE FUNCTION private.schedule_jobs()
 RETURNS void
 LANGUAGE plpgsql
 SET search_path TO 'pg_temp'
AS $function$
declare j record;
begin
  -- pg_cron keys a job by name and user: run as anyone else, every job would be made twice
  if current_user <> 'postgres' then
    raise exception 'run private.schedule_jobs() as postgres, not %', current_user using errcode = '42501';
  end if;
  -- Off :00 and :30 (SOLAR-711): the edge platform is crowded at round minutes, and the reader's
  -- minute starts there. Every-minute jobs stay; jobs every 5 or 15 minutes, hourly or daily, don't
  -- start on a multiple of 5.
  for j in select * from (values
    ('alerts',               '* * * * *',          $c$select private.alerts_minute()$c$),
    ('plant-check',          '* * * * *',          $c$select private.plant_checks()$c$),
    ('plant-now',            '* * * * *',          $c$call plants.now_due_run()$c$),
    ('plant-sync',           '* * * * *',          $c$select private.call_fn('plant-jobs', '{"task":"sync"}', 55000)$c$),
    ('temps',                '* * * * *',          $c$select private.call_fn('history', '{"task":"temps"}', 55000)$c$),
    ('billing-delete',       '4-59/5 * * * *',     $c$select billing.delete_due()$c$),
    -- every 3 minutes, 04:01-05:58 UTC (40 calls; was 24 every 5): at 5-10 s a charge one call starts
    -- about 175, so 5,000 due renewals fit one window. 3 minutes, not 2: a call ends inside 150 s, so
    -- two never overlap (SOLAR-719). Its last start is billing.next_run_at's 05:58.
    ('billing-run',          '1-58/3 4-5 * * *',   $c$select private.call_fn('billing/run', '{}', 120000)$c$),
    -- error emails to admin@ by the 28 Nov rules (SOLAR-682), sent directly, not through the owner queue
    ('error-mail',           '* * * * *',          $c$select private.call_fn('error-alert', '{}', 55000)$c$),
    ('ensure-partitions',    '7 3 * * *',          $c$select private.ensure_partitions()$c$),
    ('history',              '* * * * *',          $c$select private.call_fn('history', jsonb_build_object('task', 'queue', 'shard', s.shard, 'shards', s.shards), 60000) from history.shards() s$c$),
    ('history-check',        '6 4,10,16,22 * * *', $c$select private.call_fn('history', '{"task":"check"}', 60000)$c$),
    -- SOLAR-715: each finished day's figures, and the first fill of every past day; off the reader's :00 and :30 (SOLAR-711)
    ('day-energy',           '2-27/5,32-57/5 * * * *', $c$select plants.day_energy_run(300)$c$),
    -- hourly; each plant queued once a local day after 00:10 (history.totals_queue)
    ('history-totals',       '11 * * * *',         $c$select history.totals_queue()$c$),
    ('history-trim',         '20 3 * * *',         $c$select private.call_fn('history', '{"task":"trim"}', 150000)$c$),
    ('history-delete',       '* * * * *',          $c$call private.history_delete_run()$c$),
    ('history-delete-slow',  '7-59/15 * * * *',    $c$call private.history_delete_check()$c$),
    -- 30 s past its minute: on the reader's seconds it held the reader's groups about 10 s (SOLAR-690)
    ('job-check',            '2-59/5 * * * *',     $c$select pg_sleep(30); select private.call_fn('job-check', '{}', 30000)$c$),
    ('reader-watch',         '* * * * *',          $c$call private.reader_watch_minute()$c$),
    ('notify-email',         '* * * * *',          $c$select private.call_fn('notify-email', '{}', 55000)$c$),
    ('notify-push',          '* * * * *',          $c$select private.call_fn('notify-push', '{}', 55000)$c$),
    ('purge-cron-log',       '45 4 * * *',         $c$delete from cron.job_run_details where end_time < now() - make_interval(days => 7)$c$),
    -- SOLAR-757: error reports over 364 days
    ('client-errors-trim', '48 4 * * *',         $c$call private.client_errors_trim()$c$),
    -- SOLAR-794: old rows past their keep
    ('retention-trim',       '53 4 * * *',         $c$call private.retention_trim()$c$),
    -- SOLAR-712: the admin page's numbers; off the other five-minute jobs' minutes
    ('admin-snapshot',       '3-58/5 * * * *',     $c$select private.admin_snapshot_take()$c$),
    -- SOLAR-768: names on links never used, 90 days after their end
    ('plan-link-names',     '51 4 * * *',         $c$select billing.plan_link_names_trim()$c$),
    -- SOLAR-790: each plant's inverter caps and its last two days of blocks, rebuilt from raw
    ('blocks-nightly',       '23-59 3 * * *',      $c$call plants.blocks_nightly(true)$c$),
    -- each inverter's hold, worked out once an hour for every reader (SOLAR-790)
    ('holds-hourly',         '47 * * * *',         $c$call private.holds_refresh_all()$c$),
    ('rollup-old-days',      '1-59/5 5-7 * * *',   $c$call private.rollup_old_days(8)$c$),
    -- the next minute's calls at 50 s, ahead of the round-minute crowd (SOLAR-711)
    ('reader',               '* * * * *',          $c$call private.reader_call_minute()$c$)
  ) t(name, sched, cmd) loop
    perform cron.schedule(j.name, j.sched, j.cmd);   -- by name: an existing job is updated in place
  end loop;
  -- the names before SOLAR-681 R16: gone, so no job runs twice
  perform cron.unschedule(jobname) from cron.job where jobname in ('sunsynk-poll', 'sunsynk-recover', 'sunsynk-plant-energy',
    -- SOLAR-794: its tables went in SOLAR-790
    'grid-off',
    -- SOLAR-790 plan 3b: public.agg_minute is no longer written
    'agg-minute-rollup');
end $function$;


CREATE OR REPLACE FUNCTION plants.login_word(p_login uuid, p_at timestamp with time zone DEFAULT now())
 RETURNS text
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- R4: ok | needs_reconnect | not_answering (10 min, as the brand-down alert) | couldnt_refresh
  -- (our side) | reconnected (until the first good reading); null for a removed login
  select case
    when l.status = 'disabled' then null
    when l.status = 'needs_reconnect' then 'needs_reconnect'
    when l.last_try = 'vendor' and coalesce(l.last_ok_at, l.linked_at) < p_at - interval '10 minutes' then 'not_answering'
    when l.last_try = 'ours' and coalesce(l.last_ok_at, l.linked_at) < p_at - interval '3 minutes' then 'couldnt_refresh'
    when l.reconnected_at is not null
     -- a minute read since (the raw readings of their 8 days, SOLAR-790 plan 3b)
     and not exists (select 1 from plants.login_plants lp join public.readings r
                        on r.plant_id = lp.plant and r.ts >= extract(epoch from l.reconnected_at)::bigint
                       and r.ts >= extract(epoch from p_at)::bigint - 8 * 86400
                      where lp.login = l.id)
     -- past the raw readings' 8 days: an inverter's block read live, wholly after the reconnect
     and not exists (select 1 from plants.login_plants lp join plants.inverter_5m k
                        on k.plant_id = lp.plant and k.ts >= (extract(epoch from l.reconnected_at)::bigint + 299) / 300 * 300
                       and k.sn <> '' and k.live_s > 0
                      where lp.login = l.id) then 'reconnected'
    else 'ok' end
    from plants.logins l where l.id = p_login
$function$;


CREATE OR REPLACE FUNCTION public.email_sweep()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
declare
  now_s bigint := extract(epoch from now())::bigint;
  b plants.brand_state;
  tried int;
  failing int;
  t_all int := 0;
  f_all int := 0;
  down boolean;
  r record;
  n_stale int := 0;
  n_rep int := 0;
  rd_plant bigint[]; rd_at bigint[];
begin
  -- Each brand's cloud on its own (R17): one brand's outage never mutes another's alerts. A
  -- login counts when poll tried it in the last 10 minutes; it is failing when its last try
  -- was the brand's fault two rounds in a row (vendor_n; SOLAR-727, was nothing good for 10 min).
  -- Down: over half failing, and at least 3 of them, or all of them when fewer than 3 were
  -- tried (0119). Back on the first run it is not down (SOLAR-727, was 15 min). Outage ids come from one sequence, so mail keys never meet across brands.
  for b in select * from plants.brand_state order by brand for update loop
    select count(*) filter (where a.last_try_at > now() - interval '10 minutes'),
           count(*) filter (where a.last_try_at > now() - interval '3 minutes' and a.last_try = 'vendor'
                              and a.vendor_n >= 2)
      into tried, failing
      from plants.login_info a where a.status = 'ok' and a.brand = b.brand;
    t_all := t_all + tried; f_all := f_all + failing;
    down := failing >= least(3, tried) and failing > 0 and failing * 2 > tried;

    if down and not b.down then
      b.down := true; b.outage_id := nextval('plants.outage_id_seq'); b.clear_since := null;
      b.down_since := (select extract(epoch from min(coalesce(a.last_ok_at, a.linked_at)))::bigint
                         from plants.login_info a
                        where a.status = 'ok' and a.brand = b.brand and a.last_try = 'vendor'
                          and a.last_try_at > now() - interval '3 minutes'
                          and a.vendor_n >= 2);
    elsif down then
      b.clear_since := null;
    elsif b.down then
      b.clear_since := coalesce(b.clear_since, now());
      if b.clear_since <= now() then                -- SOLAR-727: back at once (was 15 min)
        -- Back: everyone told it was down hears it is back.
        insert into public.email_queue (user_id, plant_id, kind, key, pair_key, data, priority)
        select q.user_id, q.plant_id, 'brand_back', 'brand_back:' || b.outage_id, q.key,
               jsonb_build_object('since', b.down_since, 'at', extract(epoch from b.clear_since)::bigint, 'brand', b.brand), 0
          from public.email_queue q
         where q.key = 'brand_down:' || b.outage_id
        on conflict do nothing;
        b.down := false; b.up_at := now(); b.clear_since := null;
      end if;
    end if;
    if b.down then
      -- Users on a failing login; one email each, about their first plant on it.
      -- Run every minute of the outage, so a login that fails later is told too.
      insert into public.email_queue (user_id, plant_id, kind, key, data, priority)
      select distinct on (pu.user_id) pu.user_id, pu.plant_id, 'brand_down', 'brand_down:' || b.outage_id,
             jsonb_build_object('since', b.down_since, 'brand', b.brand), 0
        from plants.login_info a join plants.user_plants pu on pu.account_id = a.id
       where a.status = 'ok' and a.brand = b.brand and a.last_try = 'vendor' and a.last_try_at > now() - interval '3 minutes'
         and a.vendor_n >= 2
         and private.plant_live(pu.user_id, pu.plant_id)                          -- 0256
       order by pu.user_id, pu.linked_at
      on conflict do nothing;
    end if;
    update plants.brand_state set down = b.down, outage_id = b.outage_id, down_since = b.down_since,
           up_at = b.up_at, clear_since = b.clear_since
     where brand = b.brand;
  end loop;

  -- 1A (SOLAR-682): "reconnected" once the first plant on the login reads again: its first
  -- reader minute at or after the reconnect, when the app's "Reconnected" ends (plants.login_word).
  -- It names the login and that plant; a login with no plant sends it at once. Everyone told
  -- "stopped" hears it once: it pairs with each plant's newest "stopped" not yet answered, however
  -- many deaths came between (a quick fail again, a copy's own death), and is one per login as that
  -- was ('one email per login'). "since": the login's last reader minute before the reconnect, else
  -- that "stopped"'s death's last good reading (R28). Run only when a login came back: plpgsql plans
  -- a statement on its first run, so a sweep with none plans (and locks) no readings part.
  if exists (select 1 from plants.logins_back(now() - interval '7 days')) then
  insert into public.email_queue (user_id, plant_id, kind, key, pair_key, data, priority, status, last_error)
  select l.user_id, d.plant_id, 'relinked',
         'relinked:' || l.login || ':' || coalesce(d.plant_id::text, '-') || ':' || extract(epoch from l.reconnected_at)::bigint, d.key,
         jsonb_build_object('account', l.login, 'login', l.username, 'plant', rd.name,
                            'since', coalesce(lr.ts, extract(epoch from (plants.last_death(l.login, d.created_at)).last_ok_at)::bigint,
                                              (d.data->>'since')::bigint),
                            'at', coalesce(rd.ts, extract(epoch from l.reconnected_at)::bigint), 'plants', d.data->'plants'), 0,
         case when d.status = 'skipped' then 'skipped' else 'queued' end,
         case when d.status = 'skipped' then 'one email per login' end
    from plants.logins_back(now() - interval '7 days') l
    cross join lateral (
      select z.* from (
        select distinct on (q.plant_id) q.* from public.email_queue q
         where q.user_id = l.user_id and q.kind = 'needs_relink' and q.data->>'account' = l.login::text
           -- a plant still on the login; the no-plant "stopped" only while the login has none
           and case when q.plant_id is null
                    then not exists (select 1 from plants.user_plants pu where pu.user_id = l.user_id and pu.account_id = l.login)
                    else exists (select 1 from plants.user_plants pu
                                  where pu.user_id = l.user_id and pu.plant_id = q.plant_id and pu.account_id = l.login) end
           -- one the owner got or still may get: never one dropped at send
           and not exists (select 1 from msg.outbox o where o.event_id = q.id and o.channel = 'email' and o.status in ('dropped', 'failed'))
         order by q.plant_id, q.id desc) z
       where not exists (select 1 from public.email_queue x where x.user_id = l.user_id and x.pair_key = z.key)) d
    -- the first minute read after the reconnect, and the last before it: the raw readings (SOLAR-790
    -- plan 3b) of the last day only, so a sweep never plans over (and locks) older day tables
    -- (SOLAR-774). The sweep runs every minute: a reconnect's first reading is found the minute it
    -- lands; a login dead over a day takes its death's last good reading as "since"
    left join lateral (select x.ts, coalesce(pu.plant_name, 'Plant ' || pu.plant_id) name
                         from plants.user_plants pu
                         join public.readings x on x.plant_id = pu.plant_id and x.ts >= extract(epoch from l.reconnected_at)::bigint
                                                 and x.ts > now_s - 86400
                        where pu.account_id = l.login and pu.user_id = l.user_id
                        order by x.ts limit 1) rd on true
    left join lateral (select max(m.ts) ts
                         from plants.user_plants pu
                         cross join lateral (select x.ts from public.readings x
                                              where x.plant_id = pu.plant_id and x.ts < extract(epoch from l.reconnected_at)::bigint
                                                and x.ts > now_s - 86400
                                              order by x.ts desc limit 1) m
                        where pu.account_id = l.login and pu.user_id = l.user_id) lr on true
   where (rd.ts is not null or d.plant_id is null)
  on conflict do nothing;
  end if;

  -- No readings (SOLAR-772): 60 minutes with no newer upload saved (plants.quiet, SOLAR-806), for the plant or one inverter,
  -- the same for every upload pace. The 60 end at the last finished minute, never this run's clock:
  -- the plant's last alert step (stepped_ts), or the last good try of the login that reads it, one
  -- minute back as the mark can land in the next (a plant whose loggers answer without an upload
  -- time saves no row, so its step stops). The saved readings themselves are asked, so one whose step
  -- has not run counts. Only while the brand answers that login (poll_jobs_v2's pick), not during
  -- an outage of the brand (that has its own message), nor for 60 minutes after one or after the
  -- plant started again (0174).
  begin
    -- The reading logins are looked up only when a plant or inverter quiet 59 minutes by the clock
    -- (a step can be a minute ahead of it) could be told: an open seat and a login that may read it, answering now (SOLAR-774)
    if exists (
      select 1 from (
        select x.plant_id from private.plant_alert_state x
         where not x.stale and plants.quiet(coalesce(x.new_ts, x.last_dev), now_s + 60) = 'offline'
        union
        select i.plant_id from private.inverter_alert_state i join private.plant_alert_state x on x.plant_id = i.plant_id
         where not i.stale and plants.quiet(coalesce(i.new_ts, i.last_dev), now_s + 60) = 'offline'
           and not x.stale and x.stepped_ts > now_s - 180
           and exists (select 1 from plants.inverter_info v where v.sn = i.sn and v.plant_id = i.plant_id)) q
       where exists (select 1 from billing.seats se
                      where se.plant = q.plant_id and se.chosen_at <= now() and (se.closed_at is null or se.closed_at > now()))
         and exists (select 1 from plants.login_info a
                      where a.status = 'ok' and a.last_try = 'ok' and a.last_try_at > now() - interval '3 minutes'
                        and (exists (select 1 from plants.list_info l where l.login = a.id and l.plant = q.plant_id and l.gone_at is null)
                             or a.kind = 'share' and exists (select 1 from plants.claim_info c where c.plant = q.plant_id)))) then
      select array_agg(k.plant), array_agg(extract(epoch from date_trunc('minute', a.last_try_at))::bigint - 60) into rd_plant, rd_at
        from (select distinct on (x.plant) x.plant, x.lane from billing.reading_routes_set(now()) x
               order by x.plant, x.via_share, x.since, x.lane) k
        join plants.login_info a on a.id = k.lane
       where a.status = 'ok' and a.last_try = 'ok' and a.last_try_at > now() - interval '3 minutes';
    end if;
    -- planned only then: the checks read the day parts of readings, and planning them costs (SOLAR-774).
    -- w.since is never over 3,900 s back: the fixed bound only keeps the older days out of the plan
    if rd_plant is not null then
    for r in
      select s.plant_id, s.last_dev from private.plant_alert_state s
        join unnest(rd_plant, rd_at) as t(plant, at) on t.plant = s.plant_id
       cross join lateral (select greatest(t.at, s.stepped_ts) - 3600 as since) w   -- plants.quiet's 60 min
       where not s.stale and plants.quiet(coalesce(s.new_ts, s.last_dev), w.since + 3600) = 'offline'
         and not coalesce((select extract(epoch from max(private.device_ts(x.device_time)) at time zone plants.tz(s.plant_id)) > s.last_dev
                             from public.readings x where x.plant_id = s.plant_id and x.ts > w.since and x.ts > now_s - 4000
                              and private.device_ts(x.device_time) is not null), false)
         and not coalesce(s.started_at > w.since and s.started_at <= now_s, false)   -- 0174
         -- A6 (SOLAR-682): the stored reason has its own message, or the fault is ours
         and not private.readings_said_elsewhere(s.plant_id)
         and exists (select 1 from plants.brand_state bs
                      where bs.brand = plants.brand_of(s.plant_id) and not bs.down
                        and (bs.up_at is null or bs.up_at <= to_timestamp(w.since)))
       for update of s skip locked
    loop
      update private.plant_alert_state set stale = true, stale_key = 'logger_stale:' || r.plant_id || ':' || r.last_dev,
             stale_clear_at = null
       where plant_id = r.plant_id;
      perform private.email_enqueue_plant(r.plant_id, 'logger_stale', 'logger_stale:' || r.plant_id || ':' || r.last_dev,
        jsonb_build_object('since', r.last_dev));
      n_stale := n_stale + 1;
    end loop;
    -- One inverter quiet while another on the plant still reports (0119), so the plant's steps go on
    -- and stepped_ts is the clock. An inverter no longer on the plant is left alone.
    for r in
      select i.plant_id, i.sn, i.last_dev, coalesce(nullif(m.alias, ''), 'Inverter ' || i.sn) as inverter
        from private.inverter_alert_state i
        join private.plant_alert_state s on s.plant_id = i.plant_id
        join unnest(rd_plant) as t(plant) on t.plant = i.plant_id
        left join plants.meta_info m on m.sn = i.sn
       cross join lateral (select s.stepped_ts - 3600 as since) w   -- plants.quiet's 60 min
       where not i.stale and plants.quiet(coalesce(i.new_ts, i.last_dev), s.stepped_ts) = 'offline'
         and s.stepped_ts > now_s - 180              -- poll not running is ours, not the inverter's
         and not coalesce((select extract(epoch from max(private.device_ts(x.device_time)) at time zone plants.tz(i.plant_id)) > i.last_dev
                             from public.readings x where x.sn = i.sn and x.plant_id = i.plant_id and x.ts > w.since and x.ts > now_s - 4000
                              and private.device_ts(x.device_time) is not null), false)
         and not coalesce(s.started_at > w.since and s.started_at <= now_s, false)   -- 0174
         and not private.readings_said_elsewhere(i.plant_id)
         and not s.stale and coalesce(s.new_ts, s.last_dev) is not null and plants.quiet(coalesce(s.new_ts, s.last_dev), s.stepped_ts) is null
         and exists (select 1 from plants.inverter_info v where v.sn = i.sn and v.plant_id = i.plant_id)
         and exists (select 1 from plants.brand_state bs
                      where bs.brand = plants.brand_of(i.plant_id) and not bs.down
                        and (bs.up_at is null or bs.up_at <= to_timestamp(w.since)))
       for update of i skip locked
    loop
      update private.inverter_alert_state set stale = true, stale_key = 'logger_stale:' || r.plant_id || ':' || r.sn || ':' || r.last_dev,
             clear_at = null
       where plant_id = r.plant_id and sn = r.sn;
      perform private.email_enqueue_plant(r.plant_id, 'logger_stale', 'logger_stale:' || r.plant_id || ':' || r.sn || ':' || r.last_dev,
        jsonb_build_object('since', r.last_dev, 'inverter', r.inverter));
      n_stale := n_stale + 1;
    end loop;
    end if;
  end;

  -- No once-a-day repeat while battery hot, uneven charge or panels stopped last: each
  -- has its "back" note now (0151).

  -- Reports from 07:00 local: weekly on Monday, monthly on the 1st, yearly on 1 January,
  -- for plants linked by the first day of the period they cover (private.reports_due).
  with ins as (
    insert into public.email_queue (user_id, plant_id, kind, key, data, priority)
    select user_id, plant_id, 'report_' || period, 'report_' || period || ':' || plant_id || ':' || d,
           jsonb_build_object('today', d), 2
      from private.reports_due(now())
    on conflict do nothing
    returning 1
  )
  select count(*) into n_rep from ins;

  return jsonb_build_object('down', (select coalesce(jsonb_agg(x.brand order by x.brand), '[]') from plants.brand_state x where x.down),
                            'tried', t_all, 'failing', f_all,
                            'stale', n_stale, 'reports', n_rep);
end $function$;


CREATE OR REPLACE FUNCTION public.api_health(p_plant bigint DEFAULT NULL::bigint)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  -- the caller's right to the plant, checked once whatever rows there are (public.my_plant raises)
  with p as materialized (select public.my_plant(p_plant) as id where p_plant is not null),
  s as (
    -- the last minute read (the raw readings, SOLAR-790 plan 3b); one plant's past their 8 days, its
    -- newest block read live's last minute. All plants' (stale or not) needs only the readings
    select coalesce((select max(r.ts) from public.readings r where p_plant is null or r.plant_id = (select id from p)),
                    (select max(k.ts) + 240 from plants.inverter_5m k
                      where k.plant_id = (select id from p) and k.sn <> '' and k.live_s > 0)) as last_ts
  ),
  a as (
    select s.last_ts,
           s.last_ts is null
           or (extract(epoch from now())::bigint - s.last_ts) > 900 as stale
      from s
  )
  select case when p_plant is null
    then jsonb_build_object('stale', a.stale)
    else jsonb_build_object(
      'lastTs', a.last_ts,
      'ageSeconds', case when a.last_ts is null then null
                         else extract(epoch from now())::bigint - a.last_ts end,
      'stale', a.stale,
      'expectedIntervalSeconds', 60,
      'scope', 'plant')
  end
  from a left join p on true
$function$;


CREATE OR REPLACE FUNCTION public.api_overview(p_plant bigint DEFAULT NULL::bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
declare
  v_plant bigint := public.my_plant(p_plant);
  c record;
  pu record;
begin
  select * into c from public.plant_cfg(v_plant);
  select u.plant_id as id, u.plant_name as name into pu from plants.user_plants u
   where u.plant_id = v_plant and u.user_id = auth.uid() limit 1;
  -- an admin's view of another person's plant: that person's name for it (SOLAR-425)
  if pu.id is null then
    select u.plant_id as id, u.plant_name as name into pu from plants.user_plants u
      join private.admin_view_plants(v_plant) v on v.plant = u.plant_id and v.user_id = u.user_id limit 1;
  end if;
  -- live watts, charge and every state word are the plant's answer (plants.now: SOLAR-705, the
  -- live sample SOLAR-716); the inverter list is Equipment's own (api_inverters)
  return jsonb_build_object(
    'generatedAt', to_char(now() at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"'),
    -- the poller's last minute for this plant: api_health's answer (SOLAR-790 plan 3b)
    'lastTs', (public.api_health(v_plant)->>'lastTs')::bigint,
    'plant', jsonb_build_object('id', pu.id, 'name', coalesce(pu.name, 'My plant')),
    'config', jsonb_build_object(
      'battCapacity', c.battery_kwh, 'reserve', c.battery_reserve_pct,
      'currency', c.currency, 'timezone', plants.tz(v_plant), 'tariffImport', c.tariff_import, 'tariffExport', c.tariff_export,
      'systemKwp', c.system_kwp, 'panelTilt', c.panel_tilt, 'panelAzimuth', c.panel_azimuth,
      'geometrySource', c.geometry_source,
      'batteryBanks', c.battery_banks, 'hasBattery', c.has_battery, 'hasGrid', c.has_grid, 'featuresSource', c.features_source,
      'battPositiveMeans', c.batt_positive_means, 'battSignSource', c.batt_sign_source,
      'forecastAvailable', v_plant = public.calibration_plant()),
    -- History's progress (SOLAR-686 H16)
    'sync', history.progress(v_plant),
    'state', (select n.answer from plants.now n where n.plant = v_plant));
end $function$;


revoke all on function public.q_day_agg(bigint, date, text) from public, anon, authenticated;
grant execute on function public.q_day_agg(bigint, date, text) to service_role;

-- the jobs (agg-minute-rollup goes): run as postgres, where pg_cron is
do $$ begin
  if current_user = 'postgres' and exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform private.schedule_jobs();
  end if;
end $$;

commit;
