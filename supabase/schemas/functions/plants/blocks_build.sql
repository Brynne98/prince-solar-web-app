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
  a bigint := p_from - p_from % 300;
  b bigint := (p_to + maxcap) - (p_to + maxcap) % 300 + 300;
  nogrid boolean := coalesce((select s.features_source = 'user' and s.has_grid = false
                                from plants.settings s where s.plant_id = p_plant), false);
  n int;
begin
  if p_from is null or p_to is null or p_to <= p_from then return 0; end if;
  -- blocks not yet over stop at now: a reading's time ahead is not known yet
  b := least(b, extract(epoch from now())::bigint + 300 - extract(epoch from now())::bigint % 300);

  create temporary table if not exists blk_piece (
    sn text, t bigint, dur int, live boolean, pv real, load real, grid real, batt real, soc real,
    batt_v real, batt_c real, grid_v real, grid_v2 real, grid_v3 real, grid_hz real, out_v real, out_hz real,
    ac_c real, dc_c real, present boolean) on commit drop;
  truncate blk_piece;

  insert into blk_piece
  with inv as (
    select i.sn from private.inverters i where i.plant_id = p_plant
    union select r.sn from public.readings r where r.plant_id = p_plant and r.ts >= a - maxcap and r.ts < b
    union select h.sn from public.inverter_history h where h.plant_id = p_plant and h.ts >= a - maxcap and h.ts < b
  ),
  cap as (
    select i.sn, least(coalesce(f.live_cap_s, 360), maxcap) as lc, least(coalesce(f.hist_cap_s, 360), maxcap) as hc
      from inv i left join plants.inverter_facts f on f.sn = i.sn
  ),
  lr as (
    select r.*, lag(r.device_time) over (partition by r.sn order by r.ts) as prev_dt,
           lead(r.ts) over (partition by r.sn order by r.ts) as nx
      from public.readings r
     where r.plant_id = p_plant and r.ts >= a - maxcap and r.ts < b
  ),
  lf as (
    -- a reading is fresh when its upload time moved; carried and held rows repeat the last upload
    select lr.*, max(case when lr.device_time is null or lr.device_time is distinct from lr.prev_dt then lr.ts end)
                   over (partition by lr.sn order by lr.ts rows unbounded preceding) as fresh_ts
      from lr
  ),
  live as (
    select lf.sn, lf.ts as s, least(coalesce(lf.nx, b), coalesce(lf.fresh_ts, lf.ts) + c.lc) as e, true as live,
           lf.pv_w::real as pv, lf.load_w::real as load, lf.grid_w::real as grid, lf.batt_power_w::real as batt,
           nullif(lf.batt_soc, 0)::real as soc, nullif(lf.batt_voltage_v, 0)::real as batt_v,
           (case when lf.batt_temp_c between -40 and 100 then lf.batt_temp_c end)::real as batt_c,
           lf.grid_volt_v::real as grid_v, lf.grid_volt_l2_v::real as grid_v2, lf.grid_volt_l3_v::real as grid_v3,
           nullif(lf.grid_freq_hz, 0)::real as grid_hz, lf.output_volt_v::real as out_v, nullif(lf.output_freq_hz, 0)::real as out_hz,
           null::real as ac_c, null::real as dc_c,
           -- L1 over 100 V is On; a dated 0 V or a low voltage is Off; an undated 0 V does not vote
           case when lf.grid_volt_v is not null and (lf.grid_volt_v <> 0 or lf.device_time is not null)
                then public.grid_live(lf.grid_volt_v) end as present
      from lf join cap c on c.sn = lf.sn
  ),
  hr as (
    -- a history sample under a live reading's hold starts where that hold ends, and stops at the
    -- next live reading: the live reading is the better one
    select h.*, lead(h.ts) over (partition by h.sn order by h.ts) as nx,
           greatest(h.ts, coalesce((select max(l.e) from live l where l.sn = h.sn and l.s <= h.ts and h.ts < l.e), h.ts)) as s0
      from public.inverter_history h
     where h.plant_id = p_plant and h.ts >= a - maxcap and h.ts < b
  ),
  hist as (
    select x.sn, x.s0 as s,
           least(coalesce(x.nx, b), coalesce((select min(l.s) from live l where l.sn = x.sn and l.s >= x.s0), b), x.ts + c.hc, b) as e,
           false as live,
           x.pv_w as pv, x.load_w as load, x.grid_w as grid, x.batt_w as batt, nullif(x.soc, 0) as soc,
           nullif(x.batt_v, 0) as batt_v, (case when x.batt_c between -40 and 100 then x.batt_c end) as batt_c,
           x.grid_v, null::real as grid_v2, null::real as grid_v3, nullif(x.grid_fac_hz, 0) as grid_hz,
           x.vac_v as out_v, nullif(x.fac_hz, 0) as out_hz, x.ac_c, x.dc_c,
           -- the brand's history: grid volts when it has them, else 40 Hz or more is On; an owner
           -- with no grid: the frequency is the inverter's own
           case when nogrid then null when x.grid_v is not null then public.grid_live(x.grid_v)
                when x.grid_fac_hz is not null then x.grid_fac_hz >= 40 end as present
      from hr x join cap c on c.sn = x.sn
  ),
  iv as (
    select * from live where e > s
    union all
    select * from hist where e > s
  ),
  bp as (
    -- every moment something changes: a reading starts or stops, a block starts
    select distinct t from (
      select greatest(iv.s, a) as t from iv where iv.e > a and iv.s < b
      union all select least(iv.e, b) from iv where iv.e > a and iv.s < b
      union all select g from generate_series(a, b, 300) g) z
     where t >= a and t <= b
  ),
  seg as (select t, lead(t) over (order by t) as t2 from bp),
  ev as (
    -- per inverter, the newest reading started at or before each moment
    select z.sn, z.t, z.t2, max(z.s) over (partition by z.sn order by z.t, z.k rows unbounded preceding) as s
      from (select i.sn, sg.t, sg.t2, null::bigint as s, 1 as k from inv i cross join seg sg where sg.t2 is not null
            union all
            select iv.sn, greatest(iv.s, a - maxcap), null, iv.s, 0 from iv) z
  )
  select ev.sn, ev.t, (ev.t2 - ev.t)::int, iv.live, iv.pv, iv.load, iv.grid, iv.batt, iv.soc,
         iv.batt_v, iv.batt_c, iv.grid_v, iv.grid_v2, iv.grid_v3, iv.grid_hz, iv.out_v, iv.out_hz, iv.ac_c, iv.dc_c, iv.present
    from ev
    join iv on iv.sn = ev.sn and iv.s = ev.s
   where ev.t2 is not null and ev.t < iv.e;

  insert into plants.inverter_5m as o (plant_id, ts, sn, covered_s, live_s, pv_wh, load_wh, grid_pos_wh, grid_neg_wh,
    batt_pos_wh, batt_neg_wh, pv_max_w, pv_max_ts, load_max_w, load_max_ts, grid_pos_max_w, grid_neg_max_w,
    batt_pos_max_w, batt_neg_max_w, soc_last, soc_min, soc_max, batt_v_avg, batt_c_avg, batt_c_max,
    grid_v_avg, grid_v_min, grid_v_max, grid_v2_min, grid_v2_max, grid_v3_min, grid_v3_max, grid_hz_min, grid_hz_max,
    out_v_min, out_v_max, out_hz_min, out_hz_max, ac_c_max, dc_c_min, dc_c_max, voted_s, grid_off_s, off_from, off_to,
    pv_total, load_total, grid_in_total, grid_out_total, batt_chg_total, batt_dis_total,
    pv_today, load_today, grid_in_today, grid_out_today, batt_chg_today, batt_dis_today, built_at)
  select p_plant, k.blk, k.sn, k.covered_s, k.live_s, k.pv_wh, k.load_wh, k.grid_pos_wh, k.grid_neg_wh,
         k.batt_pos_wh, k.batt_neg_wh, k.pv_max_w, k.pv_max_ts, k.load_max_w, k.load_max_ts, k.grid_pos_max_w, k.grid_neg_max_w,
         k.batt_pos_max_w, k.batt_neg_max_w, k.soc_last, k.soc_min, k.soc_max, k.batt_v_avg, k.batt_c_avg, k.batt_c_max,
         k.grid_v_avg, k.grid_v_min, k.grid_v_max, k.grid_v2_min, k.grid_v2_max, k.grid_v3_min, k.grid_v3_max, k.grid_hz_min, k.grid_hz_max,
         k.out_v_min, k.out_v_max, k.out_hz_min, k.out_hz_max, k.ac_c_max, k.dc_c_min, k.dc_c_max,
         k.voted_s, k.grid_off_s, k.off_from, k.off_to,
         c.pv_total_kwh, c.load_total_kwh, c.grid_import_total_kwh, c.grid_export_total_kwh, c.batt_chg_total_kwh, c.batt_dischg_total_kwh,
         c.pv_today_kwh, c.load_today_kwh, c.grid_import_today_kwh, c.grid_export_today_kwh, c.batt_chg_today_kwh, c.batt_dischg_today_kwh,
         now()
    from (
      select p.sn, p.t - p.t % 300 as blk,
             sum(p.dur)::smallint as covered_s,
             coalesce(sum(p.dur) filter (where p.live), 0)::smallint as live_s,
             (sum(greatest(p.pv, 0) * p.dur) / 3600)::real as pv_wh,
             (sum(greatest(p.load, 0) * p.dur) / 3600)::real as load_wh,
             (sum(greatest(p.grid, 0) * p.dur) / 3600)::real as grid_pos_wh,
             (sum(greatest(-p.grid, 0) * p.dur) / 3600)::real as grid_neg_wh,
             (sum(greatest(p.batt, 0) * p.dur) / 3600)::real as batt_pos_wh,
             (sum(greatest(-p.batt, 0) * p.dur) / 3600)::real as batt_neg_wh,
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
             min(p.out_v) as out_v_min, max(p.out_v) as out_v_max, min(p.out_hz) as out_hz_min, max(p.out_hz) as out_hz_max,
             max(p.ac_c) as ac_c_max, min(p.dc_c) as dc_c_min, max(p.dc_c) as dc_c_max,
             coalesce(sum(p.dur) filter (where p.present is not null), 0)::smallint as voted_s,
             coalesce(sum(p.dur) filter (where not p.present), 0)::smallint as grid_off_s,
             min(p.t) filter (where not p.present) as off_from,
             max(p.t + p.dur) filter (where not p.present) as off_to
        from blk_piece p
       group by p.sn, p.t - p.t % 300) k
    left join lateral (
      -- the counters of the block's last live reading
      select r.* from public.readings r
       where r.plant_id = p_plant and r.sn = k.sn and r.ts >= k.blk and r.ts < k.blk + 300
       order by r.ts desc limit 1) c on true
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
    ac_c_max = excluded.ac_c_max, dc_c_min = excluded.dc_c_min, dc_c_max = excluded.dc_c_max,
    voted_s = excluded.voted_s, grid_off_s = excluded.grid_off_s, off_from = excluded.off_from, off_to = excluded.off_to,
    pv_total = coalesce(excluded.pv_total, o.pv_total), load_total = coalesce(excluded.load_total, o.load_total),
    grid_in_total = coalesce(excluded.grid_in_total, o.grid_in_total), grid_out_total = coalesce(excluded.grid_out_total, o.grid_out_total),
    batt_chg_total = coalesce(excluded.batt_chg_total, o.batt_chg_total), batt_dis_total = coalesce(excluded.batt_dis_total, o.batt_dis_total),
    pv_today = coalesce(excluded.pv_today, o.pv_today), load_today = coalesce(excluded.load_today, o.load_today),
    grid_in_today = coalesce(excluded.grid_in_today, o.grid_in_today), grid_out_today = coalesce(excluded.grid_out_today, o.grid_out_today),
    batt_chg_today = coalesce(excluded.batt_chg_today, o.batt_chg_today), batt_dis_today = coalesce(excluded.batt_dis_today, o.batt_dis_today),
    built_at = excluded.built_at
   where excluded.covered_s >= o.covered_s;
  get diagnostics n = row_count;

  -- the plant: at each moment, every inverter known or nothing
  insert into plants.plant_5m as o (plant_id, ts, covered_s, bought_wh, sold_wh, voted_s, grid_off_s, off_from, off_to)
  select p_plant, m.t - m.t % 300,
         coalesce(sum(m.dur) filter (where m.all_in), 0)::smallint,
         (sum(greatest(m.grid, 0) * m.dur) filter (where m.all_in) / 3600)::real,
         (sum(greatest(-m.grid, 0) * m.dur) filter (where m.all_in) / 3600)::real,
         coalesce(sum(m.dur) filter (where m.present is not null), 0)::smallint,
         -- one inverter On is On
         coalesce(sum(m.dur) filter (where not m.present), 0)::smallint,
         min(m.t) filter (where not m.present), max(m.t + m.dur) filter (where not m.present)
    from (select p.t, min(p.dur) as dur, bool_or(p.present) as present,
                 sum(p.grid) as grid,
                 count(p.grid) = (select count(*) from (
                   select i.sn from private.inverters i where i.plant_id = p_plant
                   union select q.sn from blk_piece q) n) as all_in
            from blk_piece p group by p.t) m
   group by m.t - m.t % 300
  on conflict (plant_id, ts) do update set
    covered_s = excluded.covered_s, bought_wh = excluded.bought_wh, sold_wh = excluded.sold_wh,
    voted_s = excluded.voted_s, grid_off_s = excluded.grid_off_s, off_from = excluded.off_from, off_to = excluded.off_to
   where excluded.covered_s >= o.covered_s
      or (excluded.covered_s = 0 and o.covered_s = 0 and excluded.voted_s >= o.voted_s);

  -- strings: each row holds to the next of its string, at most its inverter's live cap
  insert into plants.string_5m as o (plant_id, ts, sn, no, covered_s, wh, max_w, max_ts, volt_avg, today_kwh)
  select p_plant, g.blk, x.sn, x.no,
         sum(least(x.e, g.blk + 300) - greatest(x.ts, g.blk))::smallint,
         (sum(greatest(x.power_w, 0) * (least(x.e, g.blk + 300) - greatest(x.ts, g.blk))) / 3600)::real,
         max(x.power_w)::real, (array_agg(greatest(x.ts, g.blk) order by x.power_w desc nulls last, x.ts))[1],
         (sum(x.volt_v * (least(x.e, g.blk + 300) - greatest(x.ts, g.blk)))
            / nullif(sum(least(x.e, g.blk + 300) - greatest(x.ts, g.blk)) filter (where x.volt_v is not null), 0))::real,
         (array_agg(x.today_kwh order by x.ts desc))[1]::real
    from (select st.sn, st.no, st.ts, st.power_w, st.volt_v, st.today_kwh,
                 least(coalesce(lead(st.ts) over (partition by st.sn, st.no order by st.ts), b),
                       st.ts + least(coalesce(f.live_cap_s, 360), maxcap), b) as e
            from public.strings st left join plants.inverter_facts f on f.sn = st.sn
           where st.plant_id = p_plant and st.ts >= a - maxcap and st.ts < b) x
    cross join lateral generate_series(greatest(x.ts, a) - greatest(x.ts, a) % 300, x.e - 1, 300) g(blk)
   where x.e > x.ts and x.e > a
   group by g.blk, x.sn, x.no
  on conflict (plant_id, ts, sn, no) do update set
    covered_s = excluded.covered_s, wh = excluded.wh, max_w = excluded.max_w, max_ts = excluded.max_ts,
    volt_avg = excluded.volt_avg, today_kwh = coalesce(excluded.today_kwh, o.today_kwh)
   where excluded.covered_s >= o.covered_s;

  return n;
end $function$;
