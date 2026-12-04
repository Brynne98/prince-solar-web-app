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
