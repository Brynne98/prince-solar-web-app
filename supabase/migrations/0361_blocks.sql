-- SOLAR-790 step 1: history as per-inverter 5-minute blocks, built in one place.
--
-- plants.inverter_5m  one row per inverter per 5 minutes (ts = the block's start, epoch s). Energy in
--                     and out kept apart in the brand's own sign (no sign or scale applied: readers do
--                     that), the seconds the block is covered, peaks and when, SOC, battery and grid
--                     detail, grid-off seconds with the first and last Off second, the counters at the
--                     block's last live reading. sn = '' is a whole plant: old history that was only
--                     ever stored summed (agg_minute, agg_5m), converted once.
-- plants.string_5m    one row per string per 5 minutes: kWh, peak and when, volts.
-- plants.plant_5m     one row per plant per 5 minutes: grid bought and sold from the plant's net grid
--                     at each moment (inverters can import and export at once), grid-off seconds.
-- plants.day_checks  each plant-day's blocks against the inverters' own counters (plants.day_check, run
--                     nightly for yesterday); a plant with a figure off by over 5% fails its admin
--                     alarm 'reading:<plant>' (the System page's list; error-alert mails admin@ once).
--
-- plants.blocks_build(plant, from, to) recomputes every block a reading in [from, to) touches from the
-- raw readings (public.readings live, public.inverter_history history), so a late upload, a history
-- refill or a reading held across a block edge or midnight lands the same however often it runs. A
-- reading counts from its time to the next one, at most its inverter's usual upload gap
-- (private.upload_hold, SOLAR-785) after the last fresh upload; history samples by the same rule over
-- their own gaps; past that the time is not known. A history sample under a live reading's hold
-- starts where it ends. Inside the raw readings' days (7) a rebuild is the truth; before that a
-- rebuild may only add seconds, so a block whose raw readings are gone is never cut down.
--
-- Nothing reads the blocks yet (step 3 moves the readers). poll_commit builds them for every saved
-- reading from here on (a failed build only warns: the minute is kept); plants.blocks_nightly
-- (03:23 UTC) rebuilds the last two days and checks yesterday; the past is converted once,
-- separately.

begin;
set local lock_timeout = '5s';

-- the history step's samples get power, so blocks can be built from them (step 2 writes them);
alter table public.inverter_history
  add column if not exists pv_w real, add column if not exists load_w real, add column if not exists grid_w real,
  add column if not exists batt_w real, add column if not exists soc real,
  add column if not exists batt_c real, add column if not exists batt_v real, add column if not exists grid_v real,
  add column if not exists relay smallint, add column if not exists import_kwh real, add column if not exists export_kwh real;

create table if not exists plants.inverter_5m (
  plant_id bigint not null,
  ts bigint not null,
  sn text not null,
  covered_s smallint not null,
  live_s smallint not null,
  pv_wh real, load_wh real,
  grid_pos_wh real, grid_neg_wh real,      -- the brand's sign: SunSynk + is import
  batt_pos_wh real, batt_neg_wh real,      -- the brand's sign: which way is charging is a fact per plant
  soc_last real,
  batt_v_avg real, batt_c_max real,
  grid_v_avg real, grid_v_min real, grid_v_max real,        -- L1, the grid screen's line
  grid_hz_min real, grid_hz_max real,
  out_v_min real, out_v_max real, out_hz_min real, out_hz_max real,
  ac_c_max real, dc_c_min real, dc_c_max real,
  voted_s smallint, grid_off_s smallint,
  off_from smallint, off_to smallint,       -- seconds into the block: the first and last Off second
  -- the lifetime counters at the block's last live reading (the self-check's, and lifetime figures)
  pv_total real, load_total real, grid_in_total real, grid_out_total real, batt_chg_total real, batt_dis_total real,
  built_at timestamptz not null default now(),
  primary key (plant_id, ts, sn)
);

create table if not exists plants.string_5m (
  plant_id bigint not null,
  ts bigint not null,
  sn text not null,
  no int not null,
  covered_s smallint not null,
  wh real, max_w real, max_s smallint, volt_avg real, today_kwh real,   -- max_s: seconds into the block
  primary key (plant_id, ts, sn, no)
);

create table if not exists plants.plant_5m (
  plant_id bigint not null,
  ts bigint not null,
  covered_s smallint not null,              -- seconds every inverter of the plant was known
  bought_wh real, sold_wh real,            -- the net of every inverter's grid, the brand's sign
  voted_s smallint, grid_off_s smallint, off_from smallint, off_to smallint,
  -- the plant's peaks (every inverter summed at one moment), seconds into the block: the day
  -- chart's peaks
  pv_max_w real, pv_max_s smallint, load_max_w real, load_max_s smallint, grid_max_w real, grid_max_s smallint,
  primary key (plant_id, ts)
);

alter table plants.inverter_5m enable row level security;
alter table plants.string_5m enable row level security;
alter table plants.plant_5m enable row level security;
revoke all on plants.inverter_5m, plants.string_5m, plants.plant_5m from public, anon, authenticated;

create table if not exists plants.day_checks (
  plant_id bigint not null,
  day date not null,
  sn text not null,                 -- '' for the plant's own figures
  figure text not null,             -- pv, load, batt_in, batt_out, bought, sold, balance
  ours real,                        -- kWh from the blocks
  theirs real,                      -- kWh from the inverters' own counters (balance: in less out, both sides)
  covered real,                     -- share of the day the blocks cover, 0..1
  days smallint not null default 1, -- the days judged together: 7 for a 5-minute logger's battery
  flagged boolean not null,
  checked_at timestamptz not null default now(),
  primary key (plant_id, day, sn, figure)
);
alter table plants.day_checks enable row level security;
revoke all on plants.day_checks from public, anon, authenticated;

CREATE OR REPLACE FUNCTION plants.blocks_build(p_plant bigint, p_from bigint, p_to bigint)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
-- SOLAR-790: every 5-minute block a reading in [p_from, p_to) touches, recomputed from the raw
-- readings. Returns the inverter blocks written.
declare
  maxcap constant int := 1800;              -- the longest any reading may be held
  nw bigint := extract(epoch from now())::bigint;
  a bigint := p_from - p_from % 300;
  -- holds reach forward; time not yet come is not known
  b bigint := least((p_to + maxcap) - (p_to + maxcap) % 300 + 300, extract(epoch from now())::bigint);
  -- raw readings are complete from here on (kept ~8 days): a rebuild there is the truth; before it a
  -- rebuild may only add
  keep bigint := extract(epoch from now())::bigint - 7 * 86400;
  tz text := plants.tz(p_plant);
  nogrid boolean := coalesce((select s.features_source = 'user' and s.has_grid = false
                                from plants.settings s where s.plant_id = p_plant), false);
  n int;
begin
  if p_from is null or p_to is null or p_to <= p_from or b <= a then return 0; end if;

  with inv as (
    select i.sn from private.inverters i where i.plant_id = p_plant
    union select r.sn from public.readings r where r.plant_id = p_plant and r.ts >= a - maxcap and r.ts < b
    union select h.sn from public.inverter_history h where h.plant_id = p_plant and h.ts >= a - maxcap and h.ts < b
  ),
  n_inv as (select count(*) as cnt from inv),
  hcap as (
    -- history samples hold by the same rule as live ones (private.upload_hold): their median gap
    -- times 1.5, gaps of 30 s to 1 h, with 5 or more seen; else 360 s
    select g.sn, case when count(*) >= 5 then round(1.5 * percentile_cont(0.5) within group (order by g.gap))::int end as hc
      from (select h.sn, h.ts - lag(h.ts) over (partition by h.sn order by h.ts) as gap
              from public.inverter_history h
             where h.plant_id = p_plant and h.ts >= a - 86400 and h.ts < b and h.pv_w is not null) g
     where g.gap between 30 and 3600
     group by g.sn
  ),
  cap as (
    -- live readings hold to the next one, at most their inverter's own usual upload gap (SOLAR-785)
    select i.sn, least(coalesce(u.hold_s, 360), maxcap) as lc, least(coalesce(h.hc, 360), maxcap) as hc
      from inv i left join private.upload_hold(p_plant, b) u on u.sn = i.sn left join hcap h on h.sn = i.sn
  ),
  lr as (
    -- a live reading's time is its upload's (device time, in the plant's zone), when that is sane:
    -- the read can land up to a minute after it. Carried and held rows repeat an upload: one
    -- sample per upload, its first read's values
    select distinct on (y.sn, y.s) y.*
      from (select r.*,
                   case when r.device_time ~ '^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}$'
                         and extract(epoch from (r.device_time::timestamp at time zone tz))::bigint between r.ts - 1800 and r.ts + 60
                        then extract(epoch from (r.device_time::timestamp at time zone tz))::bigint
                        else r.ts end as s
              from public.readings r
             where r.plant_id = p_plant and r.ts >= a - 2 * maxcap and r.ts < b) y
     order by y.sn, y.s, y.ts
  ),
  live as (
    select x.* from (
      select lr.sn, lr.s, least(coalesce(lead(lr.s) over (partition by lr.sn order by lr.s), b), lr.s + c.lc, b) as e, true as live,
             lr.pv_w::real as pv, lr.load_w::real as load, lr.grid_w::real as grid, lr.batt_power_w::real as batt,
             nullif(lr.batt_soc, 0)::real as soc, nullif(lr.batt_voltage_v, 0)::real as batt_v,
             (case when lr.batt_temp_c between -40 and 100 then lr.batt_temp_c end)::real as batt_c,
             lr.grid_volt_v::real as grid_v, lr.grid_volt_l2_v::real as grid_v2, lr.grid_volt_l3_v::real as grid_v3,
             nullif(lr.grid_freq_hz, 0)::real as grid_hz, lr.output_volt_v::real as out_v, nullif(lr.output_freq_hz, 0)::real as out_hz,
             -- L1 over 100 V is On; a dated 0 V or a low voltage is Off; an undated 0 V does not vote
             case when lr.grid_volt_v is not null and (lr.grid_volt_v <> 0 or lr.device_time is not null)
                  then public.grid_live(lr.grid_volt_v) end as present
        from lr join cap c on c.sn = lr.sn) x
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
  hw as (
    -- per history sample: the end of the live hold it falls in, and the next live reading after it
    select u.sn, u.t, max(u.e) filter (where u.k = 0) over (partition by u.sn order by u.t, u.k rows unbounded preceding) as last_le,
           min(u.t) filter (where u.k = 0) over (partition by u.sn order by u.t desc, u.k desc
                                                 rows between unbounded preceding and 1 preceding) as next_ls,
           u.k
      from (select l.sn, l.s as t, l.e, 0 as k from live l union all select hr.sn, hr.ts, null, 1 from hr) u
  ),
  hist as (
    -- a history sample under a live reading's hold starts where that hold ends, and stops at the
    -- next live reading: the live reading is the better one
    select x.* from (
      select hr.sn, greatest(hr.ts, coalesce(w.last_le, hr.ts)) as s,
             least(coalesce(hr.nx, b), coalesce(w.next_ls, b), hr.ts + c.hc, b) as e,
             false as live,
             hr.pv_w as pv, hr.load_w as load, hr.grid_w as grid, hr.batt_w as batt, nullif(hr.soc, 0) as soc,
             nullif(hr.batt_v, 0) as batt_v, (case when hr.batt_c between -40 and 100 then hr.batt_c end) as batt_c,
             hr.grid_v, null::real as grid_v2, null::real as grid_v3, nullif(hr.grid_fac_hz, 0) as grid_hz,
             hr.vac_v as out_v, nullif(hr.fac_hz, 0) as out_hz,
             -- grid volts when the brand has them, else 40 Hz or more is On; an owner with no grid:
             -- the frequency is the inverter's own
             case when nogrid then null when hr.grid_v is not null then public.grid_live(hr.grid_v)
                  when hr.grid_fac_hz is not null then hr.grid_fac_hz >= 40 end as present
        from hr join hw w on w.sn = hr.sn and w.t = hr.ts and w.k = 1
        join cap c on c.sn = hr.sn) x
     where x.e > x.s
  ),
  iv as (select * from live union all select * from hist),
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
    -- per inverter, the newest reading started at or before each moment
    select z.sn, z.t, z.t2, max(z.s) over (partition by z.sn order by z.t, z.k rows unbounded preceding) as s
      from (select i.sn, sg.t, sg.t2, null::bigint as s, 1 as k from inv i cross join seg sg where sg.t2 is not null
            union all
            select iv.sn, iv.s, null, iv.s, 0 from iv) z
  ),
  piece as materialized (
    select ev.sn, ev.t, (ev.t2 - ev.t)::int as dur, iv.s, iv.live, iv.pv, iv.load, iv.grid, iv.batt, iv.soc,
           iv.batt_v, iv.batt_c, iv.grid_v, iv.grid_v2, iv.grid_v3, iv.grid_hz, iv.out_v, iv.out_hz, iv.present,
           (iv.pv is not null or iv.load is not null or iv.grid is not null or iv.batt is not null) as powered
      from ev join iv on iv.sn = ev.sn and iv.s = ev.s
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
           max(p.pv) as pv_max_w, (array_agg(p.t order by p.pv desc nulls last, p.t))[1] as pv_max_ts,
           max(p.load) as load_max_w, (array_agg(p.t order by p.load desc nulls last, p.t))[1] as load_max_ts,
           max(greatest(p.grid, 0)) as grid_pos_max_w, max(greatest(-p.grid, 0)) as grid_neg_max_w,
           max(greatest(p.batt, 0)) as batt_pos_max_w, max(greatest(-p.batt, 0)) as batt_neg_max_w,
           (array_agg(p.soc order by p.t desc) filter (where p.soc is not null))[1] as soc_last,
           min(p.soc) as soc_min, max(p.soc) as soc_max,
           (sum(p.batt_v * p.dur) / nullif(sum(p.dur) filter (where p.batt_v is not null), 0))::real as batt_v_avg,
           (sum(p.batt_c * p.dur) / nullif(sum(p.dur) filter (where p.batt_c is not null), 0))::real as batt_c_avg,
           max(p.batt_c) as batt_c_max,
           (sum(p.grid_v * p.dur) / nullif(sum(p.dur) filter (where p.grid_v is not null), 0))::real as grid_v_avg,
           min(p.grid_v) as grid_v_min, max(p.grid_v) as grid_v_max,
           min(p.grid_v2) as grid_v2_min, max(p.grid_v2) as grid_v2_max, min(p.grid_v3) as grid_v3_min, max(p.grid_v3) as grid_v3_max,
           min(p.grid_hz) as grid_hz_min, max(p.grid_hz) as grid_hz_max,
           min(p.out_v) filter (where p.live) as out_v_min, max(p.out_v) filter (where p.live) as out_v_max,
           min(p.out_hz) filter (where p.live) as out_hz_min, max(p.out_hz) filter (where p.live) as out_hz_max,
           coalesce(sum(p.dur) filter (where p.present is not null), 0)::smallint as voted_s,
           coalesce(sum(p.dur) filter (where not p.present), 0)::smallint as grid_off_s,
           min(p.t) filter (where not p.present) as off_from,
           max(p.t + p.dur) filter (where not p.present) as off_to
      from piece p
     group by p.sn, p.t - p.t % 300
  ),
  ins as (
    insert into plants.inverter_5m as o (plant_id, ts, sn, covered_s, live_s, pv_wh, load_wh, grid_pos_wh, grid_neg_wh,
      batt_pos_wh, batt_neg_wh, pv_max_w, pv_max_ts, load_max_w, load_max_ts, grid_pos_max_w, grid_neg_max_w,
      batt_pos_max_w, batt_neg_max_w, soc_last, soc_min, soc_max, batt_v_avg, batt_c_avg, batt_c_max,
      grid_v_avg, grid_v_min, grid_v_max, grid_v2_min, grid_v2_max, grid_v3_min, grid_v3_max, grid_hz_min, grid_hz_max,
      out_v_min, out_v_max, out_hz_min, out_hz_max, ac_c_max, dc_c_min, dc_c_max, voted_s, grid_off_s, off_from, off_to,
      pv_total, load_total, grid_in_total, grid_out_total, batt_chg_total, batt_dis_total,
      pv_today, load_today, grid_in_today, grid_out_today, batt_chg_today, batt_dis_today, built_at)
    select p_plant, coalesce(k.blk, tp.blk), coalesce(k.sn, tp.sn), coalesce(k.covered_s, 0), coalesce(k.live_s, 0),
           k.pv_wh, k.load_wh, k.grid_pos_wh, k.grid_neg_wh,
           k.batt_pos_wh, k.batt_neg_wh, k.pv_max_w, k.pv_max_ts, k.load_max_w, k.load_max_ts, k.grid_pos_max_w, k.grid_neg_max_w,
           k.batt_pos_max_w, k.batt_neg_max_w, k.soc_last, k.soc_min, k.soc_max, k.batt_v_avg, k.batt_c_avg, k.batt_c_max,
           k.grid_v_avg, k.grid_v_min, k.grid_v_max, k.grid_v2_min, k.grid_v2_max, k.grid_v3_min, k.grid_v3_max, k.grid_hz_min, k.grid_hz_max,
           least(k.out_v_min, tp.out_v_min), greatest(k.out_v_max, tp.out_v_max),
           least(k.out_hz_min, tp.out_hz_min), greatest(k.out_hz_max, tp.out_hz_max),
           tp.ac_c_max, tp.dc_c_min, tp.dc_c_max,
           coalesce(k.voted_s, 0), coalesce(k.grid_off_s, 0), k.off_from, k.off_to,
           c.pv_total_kwh, c.load_total_kwh, c.grid_import_total_kwh, c.grid_export_total_kwh, c.batt_chg_total_kwh, c.batt_dischg_total_kwh,
           c.pv_today_kwh, c.load_today_kwh, c.grid_import_today_kwh, c.grid_export_today_kwh, c.batt_chg_today_kwh, c.batt_dischg_today_kwh,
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
      batt_neg_wh = excluded.batt_neg_wh, pv_max_w = excluded.pv_max_w, pv_max_ts = excluded.pv_max_ts,
      load_max_w = excluded.load_max_w, load_max_ts = excluded.load_max_ts, grid_pos_max_w = excluded.grid_pos_max_w,
      grid_neg_max_w = excluded.grid_neg_max_w, batt_pos_max_w = excluded.batt_pos_max_w, batt_neg_max_w = excluded.batt_neg_max_w,
      soc_last = excluded.soc_last, soc_min = excluded.soc_min, soc_max = excluded.soc_max, batt_v_avg = excluded.batt_v_avg,
      batt_c_avg = excluded.batt_c_avg, batt_c_max = excluded.batt_c_max, grid_v_avg = excluded.grid_v_avg,
      grid_v_min = excluded.grid_v_min, grid_v_max = excluded.grid_v_max, grid_v2_min = excluded.grid_v2_min,
      grid_v2_max = excluded.grid_v2_max, grid_v3_min = excluded.grid_v3_min, grid_v3_max = excluded.grid_v3_max,
      grid_hz_min = excluded.grid_hz_min, grid_hz_max = excluded.grid_hz_max, out_v_min = excluded.out_v_min,
      out_v_max = excluded.out_v_max, out_hz_min = excluded.out_hz_min, out_hz_max = excluded.out_hz_max,
      ac_c_max = coalesce(excluded.ac_c_max, o.ac_c_max), dc_c_min = coalesce(excluded.dc_c_min, o.dc_c_min),
      dc_c_max = coalesce(excluded.dc_c_max, o.dc_c_max),
      voted_s = excluded.voted_s, grid_off_s = excluded.grid_off_s, off_from = excluded.off_from, off_to = excluded.off_to,
      pv_total = coalesce(excluded.pv_total, o.pv_total), load_total = coalesce(excluded.load_total, o.load_total),
      grid_in_total = coalesce(excluded.grid_in_total, o.grid_in_total), grid_out_total = coalesce(excluded.grid_out_total, o.grid_out_total),
      batt_chg_total = coalesce(excluded.batt_chg_total, o.batt_chg_total), batt_dis_total = coalesce(excluded.batt_dis_total, o.batt_dis_total),
      pv_today = coalesce(excluded.pv_today, o.pv_today), load_today = coalesce(excluded.load_today, o.load_today),
      grid_in_today = coalesce(excluded.grid_in_today, o.grid_in_today), grid_out_today = coalesce(excluded.grid_out_today, o.grid_out_today),
      batt_chg_today = coalesce(excluded.batt_chg_today, o.batt_chg_today), batt_dis_today = coalesce(excluded.batt_dis_today, o.batt_dis_today),
      built_at = excluded.built_at
     -- raw readings complete: the rebuild is the truth; older: only more seconds, or as many with
     -- as many of them live
     where o.ts >= keep or excluded.covered_s > o.covered_s
        or (excluded.covered_s = o.covered_s and excluded.live_s >= o.live_s)
    returning 1
  ),
  m as (
    -- the plant at each moment: every inverter known, or the moment does not count. The grid vote is
    -- the newest evidence's: an inverter whose reading started over a minute before another's
    -- newest does not vote
    select p.t, min(p.dur) as dur, sum(p.grid) as grid,
           count(p.grid) = (select cnt from n_inv) as all_in,
           bool_or(p.present) filter (where p.present is not null and p.s >= p.newest - 60) as present
      from (select q.*, max(q.s) filter (where q.present is not null) over (partition by q.t) as newest from piece q) p
     group by p.t
  ),
  pins as (
  insert into plants.plant_5m as o (plant_id, ts, covered_s, bought_wh, sold_wh, voted_s, grid_off_s, off_from, off_to)
  select p_plant, m.t - m.t % 300,
         coalesce(sum(m.dur) filter (where m.all_in), 0)::smallint,
         (sum(greatest(m.grid, 0) * m.dur) filter (where m.all_in) / 3600)::real,
         (sum(greatest(-m.grid, 0) * m.dur) filter (where m.all_in) / 3600)::real,
         coalesce(sum(m.dur) filter (where m.present is not null), 0)::smallint,
         -- one inverter On is On
         coalesce(sum(m.dur) filter (where not m.present), 0)::smallint,
         min(m.t) filter (where not m.present), max(m.t + m.dur) filter (where not m.present)
    from m
   group by m.t - m.t % 300
   order by 2
  on conflict (plant_id, ts) do update set
    covered_s = excluded.covered_s, bought_wh = excluded.bought_wh, sold_wh = excluded.sold_wh,
    voted_s = excluded.voted_s, grid_off_s = excluded.grid_off_s, off_from = excluded.off_from, off_to = excluded.off_to
   where o.ts >= keep or excluded.covered_s > o.covered_s
      or (excluded.covered_s = o.covered_s and excluded.voted_s >= o.voted_s)
  returning 1
  )
  select count(*) into n from ins;

  -- strings: each upload holds to the next of its string, at most its inverter's usual upload gap
  -- (a string row is written on carried minutes too: those repeat the upload)
  with cap as (
    select st.sn, least(coalesce(max(u.hold_s), 360), maxcap) as lc
      from (select distinct sn from public.strings where plant_id = p_plant and ts >= a - maxcap and ts < b) st
      left join private.upload_hold(p_plant, b) u on u.sn = st.sn group by st.sn
  ),
  rd as (
    select r.sn, r.ts,
           case when r.device_time ~ '^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}$'
                 and extract(epoch from (r.device_time::timestamp at time zone tz))::bigint between r.ts - 1800 and r.ts + 60
                then extract(epoch from (r.device_time::timestamp at time zone tz))::bigint else r.ts end as s
      from public.readings r where r.plant_id = p_plant and r.ts >= a - 2 * maxcap and r.ts < b
  ),
  x0 as (
    -- one sample per upload, timed by the upload (as readings above)
    select distinct on (st.sn, st.no, coalesce(rd.s, st.ts)) st.sn, st.no, coalesce(rd.s, st.ts) as ts, st.power_w, st.volt_v, st.today_kwh
      from public.strings st left join rd on rd.sn = st.sn and rd.ts = st.ts
     where st.plant_id = p_plant and st.ts >= a - 2 * maxcap and st.ts < b
     order by st.sn, st.no, coalesce(rd.s, st.ts), st.ts
  ),
  x as (
    select x0.*, least(coalesce(lead(x0.ts) over (partition by x0.sn, x0.no order by x0.ts), b), x0.ts + c.lc, b) as e
      from x0 join cap c on c.sn = x0.sn
  )
  insert into plants.string_5m as o (plant_id, ts, sn, no, covered_s, wh, max_w, max_ts, volt_avg, today_kwh)
  select p_plant, g.blk, x.sn, x.no,
         sum(least(x.e, g.blk + 300) - greatest(x.ts, g.blk))::smallint,
         (sum(greatest(x.power_w, 0) * (least(x.e, g.blk + 300) - greatest(x.ts, g.blk))) filter (where x.power_w is not null) / 3600)::real,
         max(x.power_w)::real, (array_agg(greatest(x.ts, g.blk) order by x.power_w desc nulls last, x.ts))[1],
         (sum(x.volt_v * (least(x.e, g.blk + 300) - greatest(x.ts, g.blk)))
            / nullif(sum(least(x.e, g.blk + 300) - greatest(x.ts, g.blk)) filter (where x.volt_v is not null), 0))::real,
         -- the block's own counter: one held over from before midnight is yesterday's
         (array_agg(x.today_kwh order by x.ts desc) filter (where x.ts >= g.blk and x.today_kwh is not null))[1]::real
    from x
    cross join lateral generate_series(greatest(x.ts, a) - greatest(x.ts, a) % 300, x.e - 1, 300) g(blk)
   where x.e > x.ts and x.e > a
   group by g.blk, x.sn, x.no
   order by 2, 3, 4
  on conflict (plant_id, ts, sn, no) do update set
    covered_s = excluded.covered_s, wh = excluded.wh, max_w = excluded.max_w, max_ts = excluded.max_ts,
    volt_avg = excluded.volt_avg, today_kwh = coalesce(excluded.today_kwh, o.today_kwh)
   where o.ts >= keep or excluded.covered_s >= o.covered_s;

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
-- lifetime counter's rise over the day (the day counter when the day before has none). Per plant:
-- grid bought and sold against the import and export counters times the grid scale, and the balance
-- (solar + bought + battery out less home + sold + battery in: the losses, ours against the
-- counters', 5% of what came in). A figure is flagged when it is off
-- by over 5% and over 0.3 kWh (a small figure's percent says nothing). Grid per inverter is not
-- judged: an inverter's grid watts are its own current, its counter the plant's meter. Only days
-- the blocks cover at least 95% are judged (a hole is the history refill's job, and a plant's link
-- day starts mid-day); the rest are kept, unflagged, with what they cover. Fake plants (brand mock)
-- are not checked: their counters never move. A logger that uploads about every 5 minutes (its
-- usual gap, private.upload_hold, 300 s or more) has its battery judged over the 7 days to p_day:
-- one reading per 5 minutes stands for 5 minutes while battery power swings each minute, so a day
-- runs up to ~6% either side of the counter while a week sums within ~2%. Returns the figures flagged. The plant's admin alarm ('reading:<plant>') follows its newest checked day.
declare
  tz text := plants.tz(p_plant);
  d0 bigint := public.day_start_epoch_tz(p_day, plants.tz(p_plant));
  d1 bigint := public.day_start_epoch_tz(p_day + 1, plants.tz(p_plant));
  dprev bigint := public.day_start_epoch_tz(p_day - 1, plants.tz(p_plant));
  d7 bigint := public.day_start_epoch_tz(p_day - 6, plants.tz(p_plant));
  d7prev bigint := public.day_start_epoch_tz(p_day - 7, plants.tz(p_plant));
  pos_out boolean := coalesce((select s.batt_positive_means from plants.settings s where s.plant_id = p_plant), 'discharging') = 'discharging';
  scale double precision := public.q_grid_feed_scale(p_plant);
  n int;
begin
  if (select i.brand from plants.plant_info i where i.id = p_plant) = 'mock' then return 0; end if;
  delete from plants.day_checks where plant_id = p_plant and day = p_day;
  with slow as (select u.sn from private.upload_hold(p_plant, d1) u where u.hold_s >= 300),
  b as (
    select sn, sum(covered_s) / (d1 - d0)::real as covered,
           sum(pv_wh) / 1000 as pv, sum(load_wh) / 1000 as load,
           sum(case when pos_out then batt_neg_wh else batt_pos_wh end) / 1000 as batt_in,
           sum(case when pos_out then batt_pos_wh else batt_neg_wh end) / 1000 as batt_out,
           sum(grid_pos_wh) / 1000 as gin, sum(grid_neg_wh) / 1000 as gout
      from plants.inverter_5m where plant_id = p_plant and ts >= d0 and ts < d1 and sn <> '' group by sn
  ),
  -- each counter's last value in the day and in the day before
  c as (
    select k.sn,
           (array_agg(k.pv_total order by k.ts desc) filter (where k.ts >= d0 and k.pv_total is not null))[1] as pv1,
           (array_agg(k.pv_total order by k.ts desc) filter (where k.ts < d0 and k.pv_total is not null))[1] as pv0,
           (array_agg(k.pv_today order by k.ts desc) filter (where k.ts >= d0 and k.pv_today is not null))[1] as pvd,
           (array_agg(k.load_total order by k.ts desc) filter (where k.ts >= d0 and k.load_total is not null))[1] as ld1,
           (array_agg(k.load_total order by k.ts desc) filter (where k.ts < d0 and k.load_total is not null))[1] as ld0,
           (array_agg(k.load_today order by k.ts desc) filter (where k.ts >= d0 and k.load_today is not null))[1] as ldd,
           (array_agg(k.batt_chg_total order by k.ts desc) filter (where k.ts >= d0 and k.batt_chg_total is not null))[1] as ch1,
           (array_agg(k.batt_chg_total order by k.ts desc) filter (where k.ts < d0 and k.batt_chg_total is not null))[1] as ch0,
           (array_agg(k.batt_chg_today order by k.ts desc) filter (where k.ts >= d0 and k.batt_chg_today is not null))[1] as chd,
           (array_agg(k.batt_dis_total order by k.ts desc) filter (where k.ts >= d0 and k.batt_dis_total is not null))[1] as ds1,
           (array_agg(k.batt_dis_total order by k.ts desc) filter (where k.ts < d0 and k.batt_dis_total is not null))[1] as ds0,
           (array_agg(k.batt_dis_today order by k.ts desc) filter (where k.ts >= d0 and k.batt_dis_today is not null))[1] as dsd,
           (array_agg(k.grid_in_total order by k.ts desc) filter (where k.ts >= d0 and k.grid_in_total is not null))[1] as gi1,
           (array_agg(k.grid_in_total order by k.ts desc) filter (where k.ts < d0 and k.grid_in_total is not null))[1] as gi0,
           (array_agg(k.grid_in_today order by k.ts desc) filter (where k.ts >= d0 and k.grid_in_today is not null))[1] as gid,
           (array_agg(k.grid_out_total order by k.ts desc) filter (where k.ts >= d0 and k.grid_out_total is not null))[1] as go1,
           (array_agg(k.grid_out_total order by k.ts desc) filter (where k.ts < d0 and k.grid_out_total is not null))[1] as go0,
           (array_agg(k.grid_out_today order by k.ts desc) filter (where k.ts >= d0 and k.grid_out_today is not null))[1] as god
      from plants.inverter_5m k
     where k.plant_id = p_plant and k.ts >= dprev and k.ts < d1 and k.sn <> ''
     group by k.sn
  ),
  t as (
    select c.sn,
           coalesce(c.pv1 - c.pv0, c.pvd) as pv, coalesce(c.ld1 - c.ld0, c.ldd) as load,
           coalesce(c.ch1 - c.ch0, c.chd) as batt_in, coalesce(c.ds1 - c.ds0, c.dsd) as batt_out,
           coalesce(c.gi1 - c.gi0, c.gid) as gin, coalesce(c.go1 - c.go0, c.god) as gout
      from c
  ),
  -- a 5-minute logger's battery: the 7 days to p_day, the lifetime counters' rise over them
  b7 as (
    select sn, sum(covered_s) / (d1 - d7)::real as covered,
           sum(case when pos_out then batt_neg_wh else batt_pos_wh end) / 1000 as batt_in,
           sum(case when pos_out then batt_pos_wh else batt_neg_wh end) / 1000 as batt_out
      from plants.inverter_5m where plant_id = p_plant and ts >= d7 and ts < d1 and sn in (select sn from slow) group by sn
  ),
  t7 as (
    select k.sn,
           (array_agg(k.batt_chg_total order by k.ts desc) filter (where k.ts >= d7 and k.batt_chg_total is not null))[1]
             - (array_agg(k.batt_chg_total order by k.ts desc) filter (where k.ts < d7 and k.batt_chg_total is not null))[1] as batt_in,
           (array_agg(k.batt_dis_total order by k.ts desc) filter (where k.ts >= d7 and k.batt_dis_total is not null))[1]
             - (array_agg(k.batt_dis_total order by k.ts desc) filter (where k.ts < d7 and k.batt_dis_total is not null))[1] as batt_out
      from plants.inverter_5m k
     where k.plant_id = p_plant and k.ts >= d7prev and k.ts < d1 and k.sn in (select sn from slow)
     group by k.sn
  ),
  inv as (
    select b.sn, f.figure, f.ours, f.theirs, b.covered, 1 as days
      from b join t on t.sn = b.sn
     cross join lateral (values ('pv', b.pv, t.pv), ('load', b.load, t.load),
                                ('batt_in', b.batt_in, t.batt_in), ('batt_out', b.batt_out, t.batt_out)) f(figure, ours, theirs)
     where f.theirs is not null
       and not (f.figure like 'batt%' and b.sn in (select sn from slow))
    union all
    select b7.sn, f.figure, f.ours, f.theirs, b7.covered, 7
      from b7 join t7 on t7.sn = b7.sn
     cross join lateral (values ('batt_in', b7.batt_in, t7.batt_in), ('batt_out', b7.batt_out, t7.batt_out)) f(figure, ours, theirs)
     where f.theirs is not null
  ),
  p as (
    select sum(covered_s) / (d1 - d0)::real as covered, sum(bought_wh) / 1000 as bought, sum(sold_wh) / 1000 as sold
      from plants.plant_5m where plant_id = p_plant and ts >= d0 and ts < d1
  ),
  pl as (
    select '' as sn, f.figure, f.ours, f.theirs, p.covered, 1 as days
      from p cross join lateral (values
        ('bought', p.bought, (select sum(gin) * scale from t having count(gin) > 0)),
        ('sold', p.sold, (select sum(gout) * scale from t having count(gout) > 0)),
        -- what went in less what came out: the inverters' losses, ours against the counters'
        ('balance', (select sum(pv) + sum(batt_out) - sum(load) - sum(batt_in) from b) + p.bought - p.sold,
                    (select sum(pv) + sum(batt_out) - sum(load) - sum(batt_in) + (sum(gin) - sum(gout)) * scale from t))) f(figure, ours, theirs)
     where p.covered > 0 and f.theirs is not null and f.ours is not null
  )
  insert into plants.day_checks (plant_id, day, sn, figure, ours, theirs, covered, days, flagged)
  select p_plant, p_day, x.sn, x.figure, round(x.ours::numeric, 2), round(x.theirs::numeric, 2), round(x.covered::numeric, 3), x.days,
         x.covered >= 0.95 and abs(x.ours - x.theirs) > greatest(0.05 * case when x.figure = 'balance' then x.base else abs(x.theirs) end, 0.3)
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

CREATE OR REPLACE PROCEDURE plants.blocks_nightly()
 LANGUAGE plpgsql
AS $procedure$
-- SOLAR-790: once a night, each plant with readings in the last two days rebuilds those two days' blocks (a build that failed inside a poll, or an upload that came late,
-- lands here) and has yesterday checked (plants.day_check). One plant per commit.
declare
  pl bigint;
  t1 bigint := extract(epoch from now())::bigint;
begin
  if not private.jobs_on() then return; end if;   -- a restored copy changes nothing
  -- not a plant whose history is being deleted
  for pl in select distinct r.plant_id from public.readings r
             where r.ts >= t1 - 2 * 86400
               and not exists (select 1 from private.history_delete_queue q where q.plant_id = r.plant_id)
             order by 1 loop
    -- up to an hour ago: the poll is building the newest blocks
    perform plants.blocks_build(pl, t1 - 2 * 86400, t1 - 3600);
    -- yesterday, finished, judged against the inverters' own counters
    perform plants.day_check(pl, (now() at time zone plants.tz(pl))::date - 1);
    commit;
  end loop;
end $procedure$;

-- poll_commit builds the blocks of what it saved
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
    perform plants.blocks_build(x.plant_id, x.lo, x.hi)
       from (select r.plant_id, min(coalesce((select max(p.ts) from public.readings p
                                               where p.sn = r.sn and p.ts < r.ts and p.ts >= r.ts - 1800), r.ts)) as lo,
                    max(r.ts) + 1 as hi
               from _rd r group by r.plant_id order by r.plant_id) x;
  exception when others then
    raise warning 'blocks_build failed: %', sqlerrm;
  end;

  return jsonb_build_object(
    'readings', n_readings,
    'strings',  n_strings,
    'plants',   to_jsonb(plant_list),
    'gaps',     to_jsonb(gaps));
end;
$function$;

-- a plant's history delete takes its blocks and checks too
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
    foreach t in array array['public.agg_minute', 'public.inverter_history', 'public.readings_5m', 'public.strings_5m',
                             'public.agg_5m', 'public.inverter_history_5m', 'public.plant_energy', 'public.grid_off',
                             'private.gaps', 'private.grid_off_progress', 'plants.day_energy', 'plants.inverter_5m',
                             'plants.string_5m', 'plants.plant_5m', 'plants.day_checks'] loop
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

-- the nightly job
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
    ('agg-minute-rollup',    '40 4 * * *',         $c$select private.agg_minute_rollup(31)$c$),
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
    ('history-totals',       '15 2 * * *',         $c$select history.totals_queue()$c$),
    ('history-trim',         '20 3 * * *',         $c$select private.call_fn('history', '{"task":"trim"}', 150000)$c$),
    ('grid-off',             '10 4 * * *',         $c$select private.grid_off_update_all()$c$),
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
    -- SOLAR-712: the admin page's numbers; off the other five-minute jobs' minutes
    ('admin-snapshot',       '3-58/5 * * * *',     $c$select private.admin_snapshot_take()$c$),
    -- SOLAR-768: names on links never used, 90 days after their end
    ('plan-link-names',     '51 4 * * *',         $c$select billing.plan_link_names_trim()$c$),
    -- SOLAR-790: each plant's inverter caps and its last two days of blocks, rebuilt from raw
    ('blocks-nightly',       '23 3 * * *',         $c$call plants.blocks_nightly()$c$),
    ('rollup-old-days',      '1-59/5 5-7 * * *',   $c$call private.rollup_old_days(31)$c$),
    -- the next minute's calls at 50 s, ahead of the round-minute crowd (SOLAR-711)
    ('reader',               '* * * * *',          $c$call private.reader_call_minute()$c$)
  ) t(name, sched, cmd) loop
    perform cron.schedule(j.name, j.sched, j.cmd);   -- by name: an existing job is updated in place
  end loop;
  -- the names before SOLAR-681 R16: gone, so no job runs twice
  perform cron.unschedule(jobname) from cron.job where jobname in ('sunsynk-poll', 'sunsynk-recover', 'sunsynk-plant-energy');
end $function$;

-- the System page's alarms carry their detail (a reading check names its figures)
CREATE OR REPLACE FUNCTION public.admin_system()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  perform private.require_admin();
  return jsonb_build_object(
    'now', now(),
    'snapshot', (select jsonb_build_object('cron', case jsonb_typeof(s.data->'cron') when 'object' then (s.data->'cron') - 'top' end, 'tables', s.data->'tables', 'errors', s.data->'errors')
                   from private.admin_snapshot s order by s.at desc limit 1),
    'server', private.admin_server(),
    'requests', private.admin_requests(),
    'alarms', (select coalesce(jsonb_agg(jsonb_build_object('name', c.name, 'since', c.since, 'detail', c.detail) order by c.since desc), '[]')
                 from private.job_checks c where c.failing),
    'feedback', (select coalesce(jsonb_agg(jsonb_build_object('id', f.id, 'at', f.created_at, 'user', u.id, 'email', u.email,
                                                              'message', f.message, 'image', f.has_image) order by f.id desc), '[]')
                   from (select * from private.feedback order by id desc limit 20) f left join auth.users u on u.id = f.user_id),
    'done', private.admin_done());
end $function$;

revoke all on function plants.blocks_build(bigint, bigint, bigint) from public, anon, authenticated;
grant execute on function plants.blocks_build(bigint, bigint, bigint) to service_role;
revoke all on function plants.day_check(bigint, date) from public, anon, authenticated;
revoke all on procedure plants.blocks_nightly() from public, anon, authenticated;

-- the job: run as postgres, where pg_cron is
do $$ begin
  if current_user = 'postgres' and exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform private.schedule_jobs();
  end if;
end $$;

commit;
