-- SOLAR-790 plan 2: the old 5-minute tables go; the blocks (plants.inverter_5m, plant_5m, string_5m)
-- hold everything past the raw readings' 8 days.
--   readers onto the blocks: plants.inverter_counters (a past day's battery counters: the lifetime
--     counters' rise over the day; the lifetime counters: the newest block's), public.email_hot_days
--     (batt_c_max), public.api_equipment (a plant silent 8+ days: its newest live blocks and their
--     strings), public.q_grid_feed_scale, private.grid_minutes (past 8 days: plants.plant_5m's votes),
--     public.api_inverter_history and history.has_extras (the blocks' temperatures and output side).
--   writers stop: private.rollup_old_days drops a raw day once its plants have blocks in it, no copy
--     (private.rollup_partition, split_partition, rollup_part_ok, rollup_try_key and rollup_slow go);
--     public.q_prune_inverter_history only deletes; public.batt_sign_detect flips raw readings only;
--     private.history_delete_run no longer deletes the old tables.
--   the blocks' temperatures and output side are filled where empty from public.inverter_history_5m,
--     their battery temperature from public.readings_5m, before the tables are dropped.
--   dropped: public.readings_5m, strings_5m, agg_5m, agg_minute, inverter_history_5m.
-- Going back: no. The tables' rows are in the dump taken before this ran
-- (~/Backups/prince-solar/<date>-pre-0419/); the functions as in the migrations before this one.

begin;
set local lock_timeout = '5s';

drop procedure if exists private.rollup_old_days(integer, interval, integer, interval);
drop function if exists private.rollup_partition(text, text, bigint, bigint, bigint);
drop function if exists private.split_partition(text, text, bigint);
drop function if exists private.rollup_part_ok(oid, text, text, bigint, bigint);
drop function if exists private.rollup_try_key();
drop table if exists private.rollup_slow;

-- the blocks' temperatures and output side where they have none, from the old 5-minute rows
update plants.inverter_5m b
   set ac_c_max = coalesce(b.ac_c_max, h.ac_max),
       dc_c_min = coalesce(b.dc_c_min, h.dc_min), dc_c_max = coalesce(b.dc_c_max, h.dc_max),
       out_v_min = coalesce(b.out_v_min, h.vac_min), out_v_max = coalesce(b.out_v_max, h.vac_max),
       out_hz_min = coalesce(b.out_hz_min, nullif(h.fac_min, 0)), out_hz_max = coalesce(b.out_hz_max, nullif(h.fac_max, 0))
  from public.inverter_history_5m h
 where h.plant_id = b.plant_id and h.sn = b.sn and h.ts = b.ts
   and ((b.ac_c_max is null and h.ac_max is not null) or (b.dc_c_max is null and h.dc_max is not null)
        or (b.out_v_min is null and h.vac_min is not null) or (b.out_hz_min is null and nullif(h.fac_min, 0) is not null));
update plants.inverter_5m b
   set batt_c_max = plants.batt_temp(f.batt_temp_c_max)
  from public.readings_5m f
 where f.plant_id = b.plant_id and f.sn = b.sn and f.ts = b.ts
   and b.batt_c_max is null and plants.batt_temp(f.batt_temp_c_max) is not null;
-- 0 V output beside a live 50 Hz (live readings before 2026-11, 495944): no outage where the brand's
-- history of the slot reads its volts at every sample; the history's volts stand (api_inverter_history:
-- under 50 V is off). Exactly 0 V only: a real dip keeps its volts
update plants.inverter_5m b
   set out_v_min = h.vac_min, out_v_max = greatest(b.out_v_max, h.vac_max)
  from public.inverter_history_5m h
 where h.plant_id = b.plant_id and h.sn = b.sn and h.ts = b.ts
   and b.out_v_min = 0 and b.out_hz_min >= 10 and h.vac_min >= 50;
-- plant blocks with Off seconds and no Off span (older rows, 2026-09-12 to 12-01): their Off is not
-- the grid rule's (538820 reads 50 Hz all day under them); and those with no span voting with no
-- inverter vote under them (495944 On under an Off history). Re-decided as private.grid_minutes read
-- the slot before this migration:
--   1. the old 5-minute readings where they voted: the slot's minutes less the most any inverter had
--      On (an inverter with nothing over 100 V had none On), Off first;
--   2. else the brand's 5-minute history: the whole slot On at 40 Hz or more, else Off;
--   3. else a block the raw readings still hold (the last 7 days): rebuilt from them;
--   4. else no vote (unknown), as before.
update plants.plant_5m f
   set voted_s = v.n * 60, grid_off_s = v.k * 60,
       off_from = case when v.k > 0 then 0 end, off_to = case when v.k > 0 then v.k * 60 end
  from (select r.plant_id, r.ts, least(max(r.n), 5) as n,
               greatest(least(max(r.n), 5) - max(case when r.grid_volt_v_max <= 100 then 0
                                                     else greatest(r.n - coalesce(r.grid_off_min, 0), 0) end), 0) as k
          from public.readings_5m r
         where r.grid_volt_v_max > 0 or r.grid_off_min > 0
         group by r.plant_id, r.ts) v
 where v.plant_id = f.plant_id and v.ts = f.ts and f.off_from is null
   and (f.grid_off_s > 0
        or not exists (select 1 from plants.inverter_5m b where b.plant_id = f.plant_id and b.ts = f.ts and b.sn <> '' and b.voted_s > 0));
update plants.plant_5m f
   set grid_off_s = case when v.on_ then 0 else f.voted_s end,
       off_from = case when v.on_ then null else 0 end,
       off_to = case when v.on_ then null else f.voted_s end
  from (select h.plant_id, h.ts, bool_or(h.gfac_max >= 40) as on_
          from public.inverter_history_5m h where h.gfac_max is not null group by h.plant_id, h.ts) v
 where v.plant_id = f.plant_id and v.ts = f.ts and f.off_from is null
   and (f.grid_off_s > 0
        or not exists (select 1 from plants.inverter_5m b where b.plant_id = f.plant_id and b.ts = f.ts and b.sn <> '' and b.voted_s > 0));
-- plant blocks voting On where their inverters voted and none of them showed a grid (over 100 V or
-- 40 Hz or more): the inverters' votes win, Off (495944, grid off on purpose: 49 blocks 2026-09-22 to
-- 10-31 read On under inverters at 0 V)
update plants.plant_5m f
   set grid_off_s = f.voted_s, off_from = 0, off_to = f.voted_s
 where f.voted_s > f.grid_off_s and f.off_from is null
   and exists (select 1 from plants.inverter_5m b where b.plant_id = f.plant_id and b.ts = f.ts and b.sn <> '' and b.voted_s > 0)
   and not exists (select 1 from plants.inverter_5m b where b.plant_id = f.plant_id and b.ts = f.ts and b.sn <> ''
                     and b.voted_s > b.grid_off_s and (b.grid_v_max > 100 or b.grid_hz_max >= 40));
do $$
declare x record;
begin
  for x in select f.plant_id, min(f.ts) as lo, max(f.ts) + 300 as hi from plants.plant_5m f
            where f.grid_off_s > 0 and f.off_from is null and f.ts >= extract(epoch from now())::bigint - 7 * 86400
              and exists (select 1 from public.readings r where r.plant_id = f.plant_id and r.ts >= f.ts and r.ts < f.ts + 300)
            group by f.plant_id loop
    perform plants.blocks_build(x.plant_id, x.lo, x.hi);
  end loop;
end $$;
update plants.plant_5m f set voted_s = 0, grid_off_s = 0 where f.grid_off_s > 0 and f.off_from is null;

CREATE OR REPLACE FUNCTION plants.inverter_counters(p_plant bigint, p_from bigint, p_to bigint DEFAULT NULL::bigint)
 RETURNS TABLE(chg double precision, dischg double precision, life double precision[])
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
 SET plan_cache_mode TO 'force_generic_plan'
AS $function$
#variable_conflict use_column
begin
  -- SOLAR-742: plpgsql with one generic plan, so a run of builds plans it once (as a SQL function
  -- its three lookups were planned over the 39 day tables at every call, ~25 ms a build)
  return query
  -- SOLAR-789: the inverters' own kWh counters, summed per inverter, never netted across them
  -- (parallel inverters can charge and discharge at once; a sum of plant minutes nets that away).
  --   chg, dischg  today's battery in and out: each inverter's newest row since p_from (the plant's
  --                midnight), as the brand's day rows sum them, so today matches the finished days;
  --                null unless every inverter has a row today (a partial sum is worse than the minutes');
  --                p_to: a past day's end, for that day's (plants.day_figures, SOLAR-715): then no life
  --   life         lifetime pv, load, imp, exp, chg, dischg: each inverter's newest row however old,
  --                grid x the CT scale (q_grid_feed_scale); null unless every inverter has one
  with inv as (select i.sn from public.plant_inverters(p_plant) i),
  x as (
    select coalesce(t.c, t5.c) as c, coalesce(t.d, t5.d) as d, coalesce(l.pv, o.pv, f.pv) as pv, coalesce(l.ld, o.ld, f.ld) as ld, coalesce(l.imp, o.imp, f.imp) as imp,
           coalesce(l.ex, o.ex, f.ex) as ex, coalesce(l.lc, o.lc, f.lc) as lc, coalesce(l.lx, o.lx, f.lx) as lx
      from inv
      left join lateral (
        select r.batt_chg_today_kwh as c, r.batt_dischg_today_kwh as d from public.readings r
         where r.sn = inv.sn and r.plant_id = p_plant and r.ts >= p_from and r.ts < coalesce(p_to, 9223372036854775807)
           and r.batt_chg_today_kwh is not null and r.batt_dischg_today_kwh is not null
         order by r.ts desc limit 1) t on true
      -- a past day (p_to) past the 8 days of minutes: its lifetime battery counters' rise over the day, from
      -- its blocks (the last block with the counters in the day's last hour, less the last one in the hour
      -- before the day): the day's counter at its end, as the brand counts it (SOLAR-790 plan 2)
      left join lateral (
        select round((z.lc::float8 - y.lc::float8)::numeric, 1)::float8 as c, round((z.lx::float8 - y.lx::float8)::numeric, 1)::float8 as d
          from (select b.batt_chg_total as lc, b.batt_dis_total as lx from plants.inverter_5m b
                 where t.c is null and p_to is not null and b.plant_id = p_plant and b.sn = inv.sn
                   and b.ts >= p_to - 3600 and b.ts < p_to and b.batt_chg_total is not null and b.batt_dis_total is not null
                 order by b.ts desc limit 1) z,
               (select b.batt_chg_total as lc, b.batt_dis_total as lx from plants.inverter_5m b
                 where t.c is null and p_to is not null and b.plant_id = p_plant and b.sn = inv.sn
                   and b.ts >= p_from - 3600 and b.ts < p_from and b.batt_chg_total is not null and b.batt_dis_total is not null
                 order by b.ts desc limit 1) y
         where z.lc >= y.lc and z.lx >= y.lx) t5 on true
      -- the newest row: today's (the usual case opens today's rows only), else however old, asked
      -- only when today has none
      left join lateral (
        select r.pv_total_kwh as pv, r.load_total_kwh as ld, r.grid_import_total_kwh as imp, r.grid_export_total_kwh as ex,
               r.batt_chg_total_kwh as lc, r.batt_dischg_total_kwh as lx
          from public.readings r
         where p_to is null and r.sn = inv.sn and r.plant_id = p_plant and r.pv_total_kwh is not null and r.ts >= p_from
         order by r.ts desc limit 1) l on true
      left join lateral (
        select r.pv_total_kwh as pv, r.load_total_kwh as ld, r.grid_import_total_kwh as imp, r.grid_export_total_kwh as ex,
               r.batt_chg_total_kwh as lc, r.batt_dischg_total_kwh as lx
          from public.readings r
         where p_to is null and l.pv is null and r.sn = inv.sn and r.plant_id = p_plant and r.pv_total_kwh is not null and r.ts < p_from
         order by r.ts desc limit 1) o on true
      -- past the 8 days of minutes, its newest block with the counters (SOLAR-790 plan 2)
      left join lateral (
        select r.pv_total as pv, r.load_total as ld, r.grid_in_total as imp, r.grid_out_total as ex,
               r.batt_chg_total as lc, r.batt_dis_total as lx
          from plants.inverter_5m r
         where p_to is null and l.pv is null and o.pv is null and r.plant_id = p_plant and r.sn = inv.sn and r.pv_total is not null
         order by r.ts desc limit 1) f on true
  ),
  -- each figure only when every inverter has it: a partial sum is worse than the brand's rows
  s as (
    select count(*) as n,
           case when count(x.c) = count(*) then sum(x.c) end as c, case when count(x.d) = count(*) then sum(x.d) end as d,
           case when count(x.pv) = count(*) then sum(x.pv) end as pv, case when count(x.ld) = count(*) then sum(x.ld) end as ld,
           case when count(x.imp) = count(*) then sum(x.imp) end as imp, case when count(x.ex) = count(*) then sum(x.ex) end as ex,
           case when count(x.lc) = count(*) then sum(x.lc) end as lc, case when count(x.lx) = count(*) then sum(x.lx) end as lx
      from x)
  select s.c, s.d,
         case when s.n > 0 and s.pv is not null then
           array[s.pv, s.ld, s.imp * coalesce(g.k, 1), s.ex * coalesce(g.k, 1), s.lc, s.lx] end
    from s
    -- grid x the CT scale (the one rule, q_grid_feed_scale), asked only when there is a lifetime grid to scale
    left join lateral (select public.q_grid_feed_scale(p_plant) as k where s.imp is not null or s.ex is not null) g on true;
end
$function$;


CREATE OR REPLACE FUNCTION public.email_hot_days(p_plant bigint)
 RETURNS integer
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- raw minutes are kept 8 days (SOLAR-790 step 4): older days count from their blocks' hottest
  -- battery reading (plants.inverter_5m.batt_c_max, SOLAR-790 plan 2)
  select count(distinct (timezone(public.plant_tz(p_plant), to_timestamp(h.ts)))::date)::int
    from (select r.ts from public.readings r
           where r.plant_id = p_plant and r.ts >= extract(epoch from now())::bigint - 30 * 86400
             and plants.batt_temp_word(r.batt_temp_c) = 'hot'
          union all
          select f.ts from plants.inverter_5m f
           where f.plant_id = p_plant and f.ts >= extract(epoch from now())::bigint - 30 * 86400
             and plants.batt_temp_word(f.batt_c_max) = 'hot') h
$function$;


CREATE OR REPLACE FUNCTION public.api_equipment(p_plant bigint DEFAULT NULL::bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
-- Equipment's inverter list (SOLAR-716): each inverter's newest row with its strings. Only the
-- Equipment tab shows it, so the overview no longer sends it every minute. SOLAR-802: the figures
-- Equipment shows, worked out here: { inverters, battery }. A string's today is its 5-minute blocks'
-- kWh (plants.string_5m, the string check's source); temperatures whole degrees; battery: modules,
-- packs (packSns: the inverters whose pack rows are shown), Ah, the hottest pack read now and
-- whether a temperature sensor is not reading (sensorOff), from the same rows. api_inverters is its
-- inverters, for an older app.
declare
  v_plant bigint := public.my_plant(p_plant);
  -- a variable, not now() in the query, so the planner cuts to the last 2 days
  v_floor bigint := extract(epoch from now())::bigint - 2 * 86400;
  v_ts    bigint;
  v_lo    bigint;  -- start of v_ts's local day: day counters count from here
  v_from  bigint;  -- the inverter list's window: the 2-day floor, or v_ts's day if older
  v_glo   bigint;  -- start of the plant's local today: a counter from before it is not today's (D1)
  v_out   jsonb;
  v_5m    boolean := false;  -- no raw minute left (silent past 8 days): the newest blocks (SOLAR-790 step 4, plan 2)
  -- a block keeps the inverter's own battery sign; the raw readings' batt_w is + = charging (plants.block_rows)
  v_pos_out boolean := coalesce((select s.batt_positive_means from plants.settings s where s.plant_id = v_plant), 'discharging') = 'discharging';
begin
  select max(ts) into v_ts from public.readings where plant_id = v_plant and ts > v_floor;
  if v_ts is null then
    -- nothing in 2 days (outage, or a plant that stopped): look further back
    select max(ts) into v_ts from public.readings where plant_id = v_plant;
  end if;
  if v_ts is null then
    -- past the 8 days of raw minutes: each inverter's newest block read live and its strings, the block's
    -- time (SOLAR-790 plan 2: plants.inverter_5m, plants.string_5m)
    select max(f.ts) into v_ts from plants.inverter_5m f where f.plant_id = v_plant and f.sn <> '' and f.live_s > 0;
    v_5m := v_ts is not null;
  end if;
  v_lo := public.day_start_epoch_tz((to_timestamp(v_ts) at time zone public.plant_tz(v_plant))::date, public.plant_tz(v_plant));
  v_from := least(v_floor, v_lo);
  -- a variable, not a CTE join: joined, the bound is unknown at plan time and the
  -- scan ran 18 ms instead of 2 (measured 2026-11-24)
  v_glo := public.day_start_epoch_tz(public.today_tz(public.plant_tz(v_plant)), public.plant_tz(v_plant));

  -- each known inverter's own last row in the window (SOLAR-555). An inverter the poller
  -- left out of the newest minute (SOLAR-296) keeps its day totals and its readAt. A row from
  -- before the plant's today (silent since yesterday) lists the inverter with no today counters
  -- (D1). Bounds are variables, not a join to a CTE, so each probe opens only the window's
  -- partitions (sn_ts index).
  with r as (
    select x.*, x.ts >= v_glo as is_today from plants.inverter_info i
      cross join lateral ((select rd.sn, rd.ts, rd.status, rd.pv_w, rd.pv_today_kwh, rd.pv_total_kwh, rd.batt_w, rd.batt_soc, rd.batt_voltage_v, rd.batt_current_a, rd.batt_temp_c,
                                  rd.batt_chg_today_kwh, rd.batt_dischg_today_kwh, rd.batt_chg_total_kwh, rd.batt_dischg_total_kwh,
                                  rd.batt2_soc, rd.batt2_voltage_v, rd.batt2_current_a, rd.batt2_power_w, rd.batt2_temp_c,
                                  rd.grid_w, rd.grid_import_today_kwh, rd.grid_export_today_kwh, rd.grid_import_total_kwh, rd.grid_export_total_kwh,
                                  rd.grid_freq_hz, rd.grid_pf, rd.grid_volt_v, rd.grid_volt_l2_v, rd.grid_volt_l3_v, rd.grid_relay_status,
                                  rd.load_w, rd.load_today_kwh, rd.load_total_kwh, rd.load_freq_hz,
                                  rd.output_w, rd.output_volt_v, rd.output_volt_l2_v, rd.output_volt_l3_v, rd.output_freq_hz, rd.device_time, false as from5
                             from public.readings rd
                            where not v_5m and rd.sn = i.sn and rd.plant_id = v_plant and rd.ts >= v_from and rd.ts <= v_ts
                            order by rd.ts desc limit 1)
                          union all
                          -- the same figures from the block: its average watts over the seconds it covers, the
                          -- battery's last charge, the volts' and hertz' mid-range, the lifetime counters at its
                          -- last live reading; what a block does not keep (status, relay, phases L2/L3, day
                          -- counters, the second bank) is none
                          (select f.sn, f.ts, null::integer, f.pv_wh * 3600 / nullif(f.covered_s, 0), null::float8, f.pv_total,
                                  (case when v_pos_out then f.batt_neg_wh - f.batt_pos_wh else f.batt_pos_wh - f.batt_neg_wh end) * 3600 / nullif(f.covered_s, 0), f.soc_last,
                                  f.batt_v_avg, null::float8, f.batt_c_max,
                                  null::float8, null::float8, f.batt_chg_total, f.batt_dis_total,
                                  null::float8, null::float8, null::float8, null::float8, null::float8,
                                  (f.grid_pos_wh - f.grid_neg_wh) * 3600 / nullif(f.covered_s, 0), null::float8, null::float8, f.grid_in_total, f.grid_out_total,
                                  (f.grid_hz_min + f.grid_hz_max) / 2, null::float8, f.grid_v_avg, null::float8,
                                  null::float8, null::text,
                                  f.load_wh * 3600 / nullif(f.covered_s, 0), null::float8, f.load_total, null::float8,
                                  null::float8, (f.out_v_min + f.out_v_max) / 2, null::float8, null::float8,
                                  (f.out_hz_min + f.out_hz_max) / 2, null::text, true
                             from plants.inverter_5m f
                            -- any age, so an inverter silent a day before the rest is still listed; a block
                            -- with no live reading (the brand's history only) is no new reading
                            where v_5m and f.sn = i.sn and f.plant_id = v_plant and f.ts <= v_ts
                              and f.live_s > 0
                            order by f.ts desc limit 1)) x
     where i.plant_id = v_plant
  ),
  -- the hold as stored (the pace it last had), even when the newest reading is old: a page view never
  -- works it out (SOLAR-790)
  hold as materialized (select h.sn, h.hold_s from private.hold_s(v_plant, extract(epoch from now())::bigint, 'live') h),   -- once, not per inverter
  st as (
    select s.sn, jsonb_agg(jsonb_build_object('id', null, 'no', s.no, 'power', s.power_w, 'voltage', s.volt_v, 'current', s.current_a,
             'today', case when r.is_today and s.ts >= v_glo then
                        (select coalesce(sum(b.wh), 0)::numeric / 1000 from plants.string_5m b
                          where b.plant_id = v_plant and b.sn = s.sn and b.no = s.no and b.ts >= v_glo) end) order by s.no) as strings
      -- the inverter's newest strings at or before its row, at most its usual upload gap older
      -- (upload_hold): a slow logger's skipped minutes have a reading but no strings row (SOLAR-785)
      from r cross join lateral (select max(x.ts) as ts from public.strings x
                                  where x.plant_id = v_plant and x.sn = r.sn and x.ts >= v_from and x.ts <= v_ts
                                    and x.ts <= r.ts
                                    and x.ts >= r.ts - coalesce((select h.hold_s from hold h where h.sn = r.sn), 360)) l
      join public.strings s on s.plant_id = v_plant and s.sn = r.sn and s.ts = l.ts
     where s.ts >= v_from and s.ts <= v_ts
     group by s.sn
  ),
  -- a block's strings: the inverter's newest string blocks at or before it, at most 15 min older (the
  -- longest upload hold): their average watts over the seconds covered, average volts, and amps from the
  -- two (a block keeps no amps; SOLAR-790 plan 2: plants.string_5m)
  st5 as (
    select y.sn, jsonb_agg(jsonb_build_object('id', null, 'no', y.no, 'power', y.w, 'voltage', y.v,
             'current', y.w / nullif(y.v, 0), 'today', null) order by y.no) as strings
      from (select r.sn, f.no, f.ts, f.wh * 3600 / nullif(f.covered_s, 0) as w, f.volt_avg as v,
                   max(f.ts) over (partition by r.sn) as top
              from r join plants.string_5m f on f.plant_id = v_plant and f.sn = r.sn
                                            and f.ts <= r.ts and f.ts >= r.ts - 900
             where r.from5) y
     where y.ts = y.top
     group by y.sn
  ),
  -- SOLAR-715: each inverter's solar and home use today, the page's figures (the plant's answer,
  -- figures.today, plants.now_build) shared out by the inverter's own 5-minute blocks on the answer's
  -- day (plants.shown_parts), so the rows as shown add up to them; one inverter's is the plant's. Its own
  -- blocks, also where history stored summed stands for the plant (plants.block_rows hides them there).
  -- Only the inverters with a row on the answer's day share it; the others have none (D1)
  -- (the answer's inverter states too: plants.now read once, SOLAR-842)
  a as (select x.answer->'figures'->'today' as t, (x.answer->>'dayStart')::bigint as lo, (x.answer->>'nextMidnight')::bigint as hi,
               x.answer->'inverters' as st
          from plants.now x where x.plant = v_plant),
  td as (
    select array_agg(r.sn order by r.sn) as sns, array_agg(o.pv order by r.sn) as pv, array_agg(o.ld order by r.sn) as ld
      from a, r left join (select b.sn, sum(b.pv_wh)::float8 as pv, sum(b.load_wh)::float8 as ld
                             from a, plants.inverter_5m b where b.plant_id = v_plant and b.ts >= a.lo and b.ts < a.hi and b.sn <> '' group by b.sn) o on o.sn = r.sn
     where r.ts >= a.lo
  ),
  tp as (
    select u.sn, u.pv, u.ld, a.lo
      from td, a, unnest(td.sns, plants.shown_parts((a.t->>'pv')::float8, td.pv), plants.shown_parts((a.t->>'load')::float8, td.ld)) u(sn, pv, ld)
  ),
  inv as (
    select r.sn,
           jsonb_build_object(
             'sn', r.sn, 'alias', coalesce(m.alias, r.sn), 'model', m.model, 'status', r.status, 'gsn', m.gsn,
             -- on_time, late or not_reporting, from the plant's answer the battery checks below read (SOLAR-802)
             'state', coalesce((select a.st->r.sn->>'state' from a), 'not_reporting'),
             'soft', m.soft_ver, 'hmi', m.hmi_ver, 'commType', m.comm_type,
             -- when the inverter took this reading, epoch seconds; a 5-minute logger can be minutes behind (0075)
             -- guarded: one malformed device_time must not take the whole snapshot down with a cast error
             -- from a 5-minute row: its slot's start
             'readAt', case when r.from5 then r.ts
                            else extract(epoch from (private.device_ts(r.device_time) at time zone public.plant_tz(v_plant)))::bigint end,
             'pv', jsonb_build_object('power', round(r.pv_w), 'today', case when r.ts >= tp.lo then tp.pv end, 'total', r.pv_total_kwh, 'strings', coalesce(st.strings, st5.strings, '[]'::jsonb),
                     -- inputs the inverter reports, wired or not (0061); the page shows the rest as unused
                     'stringSlots', m.string_slots),
             'battery', jsonb_build_object(
               'power', round(abs(r.batt_w)), 'signedPower', round(r.batt_w),
               'soc', r.batt_soc, 'voltage', r.batt_voltage_v, 'current', r.batt_current_a, 'temperature', round(plants.batt_temp(r.batt_temp_c)::numeric), 'tempWord', plants.batt_temp_word(r.batt_temp_c),
               'capacity', m.capacity_ah, 'numberOfBatteries', m.number_of_batteries,
               'todayCharged', case when r.is_today then r.batt_chg_today_kwh end,
               'todayDischarged', case when r.is_today then r.batt_dischg_today_kwh end,
               'totalCharged', r.batt_chg_total_kwh, 'totalDischarged', r.batt_dischg_total_kwh,
               -- second bank (the API's *2 fields), only when the firmware reports one (0042)
               'bank2', case when r.batt2_soc is not null then jsonb_build_object(
                 'soc', r.batt2_soc, 'voltage', r.batt2_voltage_v, 'current', r.batt2_current_a,
                 'power', r.batt2_power_w, 'temperature', round(plants.batt_temp(r.batt2_temp_c)::numeric)) end),
             'grid', jsonb_build_object(
               'power', round(r.grid_w), 'direction', case when r.grid_w >= 0 then 'importing' else 'exporting' end,
               'todayImport', case when r.is_today then r.grid_import_today_kwh end,
               'todayExport', case when r.is_today then r.grid_export_today_kwh end,
               'totalImport', r.grid_import_total_kwh, 'totalExport', r.grid_export_total_kwh,
               'frequency', r.grid_freq_hz, 'powerFactor', r.grid_pf,
               'voltage', r.grid_volt_v, 'relay', r.grid_relay_status,
               -- one entry per phase this inverter reports (L1 [, L2, L3])
               'voltages', (select jsonb_agg(v) from unnest(array[r.grid_volt_v, r.grid_volt_l2_v, r.grid_volt_l3_v]) v where v is not null)),
             'load', jsonb_build_object('power', round(r.load_w), 'today', case when r.ts >= tp.lo then tp.ld end, 'total', r.load_total_kwh, 'frequency', r.load_freq_hz),
             'output', jsonb_build_object('power', round(r.output_w), 'voltage', r.output_volt_v, 'frequency', r.output_freq_hz,
               'voltages', (select jsonb_agg(v) from unnest(array[r.output_volt_v, r.output_volt_l2_v, r.output_volt_l3_v]) v where v is not null))) as snap,
           coalesce(m.ord, 9999) as ord
      from r left join plants.meta_info m on m.sn = r.sn left join st on st.sn = r.sn left join st5 on st5.sn = r.sn left join tp on tp.sn = r.sn
  ),
  -- the inverters with a battery (a module count, else a charge read), in list order; reading: not
  -- "not reporting" by the plant's answer (plants.now, SOLAR-705 R1)
  bi as (
    select r.sn, coalesce(m.ord, 9999) as ord, coalesce(m.number_of_batteries, 1) as nb, coalesce(m.capacity_ah, 0) as ah,
           r.batt_soc as soc, plants.batt_temp(r.batt_temp_c) as t, plants.batt_temp_word(r.batt_temp_c) as word,
           plants.batt_temp(r.batt2_temp_c) as t2, plants.batt_temp_word(r.batt2_temp_c) as word2,
           r.batt2_soc is not null as two, r.batt2_soc as soc2,
           -- reports a second bank at all (a charge, volts or a temperature): it takes part in that bank's sensor check
           coalesce(r.batt2_soc, r.batt2_voltage_v, r.batt2_temp_c) is not null as has2,
           coalesce((select a.st->r.sn->>'state' from a), 'not_reporting') <> 'not_reporting' as reading
      from r left join plants.meta_info m on m.sn = r.sn
     where coalesce(m.number_of_batteries, 1) > 0 or r.batt_soc > 0
  ),
  sh as (select coalesce((select c.battery_banks = 'shared' from public.plant_cfg(v_plant) c), false) as shared),
  -- each bank an inverter reports (a second one only when it reads its charge), for its sensor (SOLAR-828)
  bk as (select bi.reading, b.no, b.soc, b.t from bi cross join lateral (values (1, bi.soc, bi.t), (2, bi.soc2, bi.t2)) b(no, soc, t)
          where b.no = 1 or bi.has2),
  -- a shared pack's rows under the inverter that reads its sensor (the slaves read -100); one whose
  -- answer came back empty this minute is likely it; else the first
  pk as (
    select bi.* from bi, sh where not sh.shared
    union all
    (select bi.* from bi, sh where sh.shared order by bi.t is null, bi.t is null and bi.soc is not null, bi.ord, bi.sn limit 1)
  ),
  -- the hottest pack read now (SOLAR-794's word), a second bank's too
  -- (each bank only with its own charge read)
  hp as (select x.t, x.word from bi cross join lateral (values (case when bi.soc is not null then bi.t end, bi.word),
                                                               (case when bi.two then bi.t2 end, bi.word2)) x(t, word)
          where bi.reading and x.t is not null order by x.t desc limit 1)
  select jsonb_build_object(
    'inverters', coalesce((select jsonb_agg(snap order by ord, sn) from inv), '[]'::jsonb),
    'battery', jsonb_build_object(
      'modules', coalesce((select case when sh.shared then max(bi.nb) else sum(bi.nb) end from bi, sh group by sh.shared), 0),
      'ah', round(coalesce((select case when sh.shared then max(bi.ah) else sum(bi.ah) end from bi, sh group by sh.shared), 0)::numeric),
      'packs', coalesce((select sum(case when pk.two then 2 else 1 end) from pk), 0),
      'packSns', coalesce((select jsonb_agg(pk.sn order by pk.ord, pk.sn) from pk), '[]'::jsonb),
      'temp', (select round(hp.t::numeric) from hp), 'tempWord', (select hp.word from hp),
      -- a sensor not reading, judged bank by bank on the inverters reading now with that bank's charge
      -- read: a shared pack has one sensor (its slaves read -100), so it is judged only when every one
      -- of them answered
      'sensorOff', coalesce((select bool_or(x.off) from (
                               select count(*) filter (where bk.soc is not null) > 0
                                      and case when sh.shared
                                               then count(*) filter (where bk.soc is not null) = count(*)
                                                    and count(*) filter (where bk.soc is not null and bk.t is not null) = 0
                                               else count(*) filter (where bk.soc is not null and bk.t is null) > 0 end as off
                                 from bk, sh where bk.reading group by sh.shared, bk.no) x), false)))
    into v_out;
  return v_out;
end $function$;


CREATE OR REPLACE FUNCTION public.q_grid_feed_scale(p_plant bigint)
 RETURNS double precision
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
 SET plan_cache_mode TO 'force_generic_plan'
AS $function$
begin
  -- definer (SOLAR-790 plan 2): the history function calls it as service_role, which cannot read plants.inverter_5m
  -- SOLAR-742: plpgsql with one generic plan, so a run of builds plans it once: a SQL function's
  -- queries are planned at every call (Postgres 17), ~45 ms over the 39 day tables for 2 ms of work.
  -- The day tables are cut at run time (the bounds are parameters and now())
  return (
  -- the plant's inverters from its inverter list, each by its newest reading, however old (the last
  -- 2 days first, so the usual call opens 2 days of rows): a slave quiet for days still counts.
  -- Scale = inverters read / those with a grid counter. Null (the totals step waits) while a listed
  -- inverter has not read and the plant is new (no reading over 2 days old): on a fresh link the CT
  -- inverter often reads first, and x1 would bank a parallel plant's grid at half. Past 2 days an
  -- inverter that never reads (gone) no longer holds the totals up
  with inv as (select i.sn from public.plant_inverters(p_plant) i),
  x as (
    select coalesce(
             (select r.grid_import_total_kwh from public.readings r
               where r.sn = inv.sn and r.plant_id = p_plant and r.grid_import_total_kwh is not null
                 and r.ts > extract(epoch from now())::bigint - 2 * 86400 order by r.ts desc limit 1),
             (select r.grid_import_total_kwh from public.readings r
               where r.sn = inv.sn and r.plant_id = p_plant and r.grid_import_total_kwh is not null
               order by r.ts desc limit 1),
             -- past the 8 days of minutes, its newest block with a counter (SOLAR-790 plan 2)
             (select r.grid_in_total from plants.inverter_5m r
               where r.plant_id = p_plant and r.sn = inv.sn and r.grid_in_total is not null
               order by r.ts desc limit 1)) as imp
      from inv
  ),
  n as (select count(*) as inv, count(x.imp) filter (where x.imp > 0) as ct, count(x.imp) as seen from x)
  -- SOLAR-742: the new-plant test only where it decides (an inverter unread and a CT seen), and as
  -- the plant's newest reading over 2 days old through its (plant_id, ts) index: as an exists, the
  -- function's generic plan read every old partition whole for a plant with none (~1.3 s a build,
  -- 40% of the minute builds over 3.5 s)
  select case when inv <= 1 then 1
              when seen < inv and ct > 0
                   and (select r.ts from public.readings r where r.plant_id = p_plant
                         and r.ts < extract(epoch from now())::bigint - 2 * 86400
                         order by r.plant_id, r.ts desc limit 1) is null
                   -- a plant back after 8+ silent days has its old readings in its blocks only: a block
                   -- read live over 2 days old (history's blocks are no reading of ours; SOLAR-790 plan 2)
                   and not exists (select 1 from plants.inverter_5m f where f.plant_id = p_plant and f.live_s > 0
                                      and f.ts < extract(epoch from now())::bigint - 2 * 86400) then null
              when ct > 0 then seen::double precision / ct
              when seen < inv then null   -- the unread one may hold the CT
              else 1 end
    from n);
end
$function$;


CREATE OR REPLACE FUNCTION private.grid_minutes(p_plant bigint, p_from bigint, p_to bigint)
 RETURNS TABLE(ts bigint, present boolean, at bigint, until bigint)
 LANGUAGE sql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
  -- G1/G2 (SOLAR-705), per minute: a vote counts while it is fresh (its inverter's: 10 min, or a
  -- slower logger's hold plus the poll's minute); of those only the ones with the newest device time
  -- vote; L1 over 100 V is On, a dated 0 V or a low voltage is Off, an undated 0 V does not vote. A
  -- minute with no stored voltage takes the brand's history: 40 Hz or more is On. until: when the
  -- deciding evidence stops saying the grid's state (G1 now: until it has passed, and due then).
  -- each inverter's freshness, as of the window's end (the one hold rule, private.hold_s)
  with vh as materialized (select u.sn, greatest(600, u.hold_s + 60) as fresh from private.hold_s(p_plant, p_to, 'live') u),
  voters as (
    -- an impossible upload time (device_ts null) is no date: it neither dates a vote nor wins
    -- "newest" over a real one (as text, '2099-02-30' beat any real time; SOLAR-785)
    select r.ts, r.sn, r.grid_volt_v, case when private.device_ts(r.device_time) is not null then r.device_time end as device_time
      from public.readings r
     where r.plant_id = p_plant
       and r.ts >= p_from - 900 and r.ts < p_to   -- 15 min before (the longest hold): where a held sample stops (hist)
       and r.grid_volt_v is not null
       and (r.grid_volt_v <> 0 or private.device_ts(r.device_time) is not null)
  ),
  fv as (
    -- the votes still fresh: an old upload carried into this minute does not vote
    select x.* from (
      select v.*, extract(epoch from (private.device_ts(v.device_time) at time zone plants.tz(p_plant)))::bigint as dev,
             coalesce((select vh.fresh from vh where vh.sn = v.sn), 600) as fresh
        from voters v) x
     where x.dev is null or x.dev >= x.ts - x.fresh
  ),
  newest as (select v.ts, max(v.device_time) as dt from fv v group by v.ts),
  ours as (
    select v.ts, bool_or(public.grid_live(v.grid_volt_v)) as present, coalesce(min(v.dev), v.ts) as at,
           -- an On vote decides (one inverter On is On), so its own freshness says how long
           coalesce(max(coalesce(v.dev, v.ts) + v.fresh) filter (where public.grid_live(v.grid_volt_v)),
                    max(coalesce(v.dev, v.ts) + v.fresh)) as until
      from fv v join newest n on n.ts = v.ts
     where v.device_time is not distinct from n.dt
     group by v.ts
  ),
  nogrid as (
    -- an owner who said "no grid": the brand's frequency is the inverter's own (G3)
    select coalesce((select c.features_source = 'user' and c.has_grid = false
                       from plants.settings c where c.plant_id = p_plant), false) as yes
  ),
  hs as materialized (
    select h.sn, h.ts, h.grid_fac_hz >= 40 as present
      from public.inverter_history h
     where h.plant_id = p_plant
       and h.ts >= p_from - 900 and h.ts < p_to
       and h.grid_fac_hz is not null
       and not (select yes from nogrid)
  ),
  -- how long each inverter's sample holds: the one shared rule, as stored (hold_s)
  -- (materialized: read only when there are samples, and once)
  hh as materialized (select u.sn, u.hold_s::bigint as hold from private.hold_s(p_plant, p_to, 'history') u),
  hist as (
    -- a history sample holds each minute up to the next sample of its inverter, as toMinutes
    -- does (minute m takes the newest sample at or before m*60+59, under the hold older): samples
    -- come every 1, 5, 10 minutes or other, so one minute per sample counted a fraction of an
    -- outage and broke the band between samples (SOLAR-783). At most the inverter's hold
    -- (hh, hold_s): a longer gap is an outage of the feed and stays empty. It stops at the next minute our
    -- own reading votes: that is newer evidence. And only past minutes, besides the sample's own:
    -- a minute read now must not be taken before its reading lands. A minute any inverter has
    -- 40 Hz or more for is On.
    select m.ts, bool_or(s.present) as present,
           coalesce(max(s.ts) filter (where s.present), max(s.ts)) as at,   -- the evidence that decided
           -- how long it says the grid's state: 10 min, or the sample's hold plus the poll's minute
           coalesce(max(s.ts + greatest(600, s.hold + 60)) filter (where s.present), max(s.ts + greatest(600, s.hold + 60))) as until
      from (select e.ts, e.present, lead(e.ts) over (partition by e.sn order by e.ts) as nx, e.nv,
                   coalesce((select hh.hold from hh where hh.sn = e.sn), 360) as hold
              from (select x.sn, x.ts, x.present,
                           -- the next minute with a vote of ours: newest first, so the frame only grows
                           min(x.m) filter (where x.sn is null) over (order by x.ts desc, x.sn nulls last
                                                                      rows between unbounded preceding and 1 preceding) as nv
                      from (select hs.sn, hs.ts, hs.present, null::bigint as m from hs
                            union all
                            -- ours by its evidence's time: a reading taken after the sample
                            select null, o.at, null, o.ts from ours o) x) e
             where e.sn is not null) s
      cross join lateral generate_series((s.ts / 60) * 60,
                                         least(s.ts + s.hold - 60, coalesce(s.nx - 60, s.ts + s.hold - 60), coalesce(s.nv - 60, s.ts + s.hold - 60),
                                               greatest(s.ts, extract(epoch from now())::bigint - 120)), 60) m(ts)
     where m.ts >= p_from and m.ts < p_to
     group by m.ts
  ),
  -- past 8 days the minutes are gone (SOLAR-783, SOLAR-790 step 4): a 5-minute slot with no minute left
  -- takes the plant's block (plants.plant_5m, SOLAR-790 plan 2), its grid votes as this rule casts them
  -- (one inverter On is On; the brand's history at 40 Hz or more where no reading voted): as many
  -- minutes as it has voted seconds, from its start, Off where the minute's middle falls in its Off
  -- span (a block built before the span was kept has none: Off from its start for its Off seconds).
  -- Only for a window of about a day that reaches back (the Grid screen's day), not for the
  -- callers that read back to the last On.
  r5 as (
    select f.ts + i * 60 as ts,
           not coalesce(f.grid_off_s > 0 and i * 60 + 30 >= coalesce(f.off_from, 0) and i * 60 + 30 < coalesce(f.off_to, f.grid_off_s), false) as present,
           f.ts + i * 60 as at
      from plants.plant_5m f
      cross join lateral generate_series(0, least(5, round(f.voted_s / 60.0)::int) - 1) i
     where f.plant_id = p_plant
       and f.ts >= p_from - p_from % 300 and f.ts < p_to
       and p_from < extract(epoch from now())::bigint - 7 * 86400 and p_to - p_from <= 90000
       and f.voted_s > 0
       and not exists (select 1 from voters v where v.ts - v.ts % 300 = f.ts)
       and f.ts + i * 60 >= p_from and f.ts + i * 60 < p_to
  )
  select o.ts, o.present, o.at, o.until from ours o where o.ts >= p_from
  union all
  select h.ts, h.present, h.at, h.until from hist h where not exists (select 1 from voters v where v.ts = h.ts)
                                                         and not exists (select 1 from r5 where r5.ts = h.ts)
  union all
  select r.ts, r.present, r.at, r.at + 600 from r5 r
$function$;


CREATE OR REPLACE FUNCTION public.api_inverter_history(p_date date DEFAULT NULL::date, p_plant bigint DEFAULT NULL::bigint)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
  with pl as (select public.my_plant(p_plant) as id),
  pz as (select public.plant_tz((select id from pl)) as tz),
  d as (select coalesce(p_date, public.today_tz((select tz from pz))) as day),
  -- the plant's day: 23 h at a clock change; a 25 h day keeps its first 24, the chart's 288 slots (SOLAR-794)
  lo as (select public.day_start_epoch_tz((select day from d), (select tz from pz)) as t0,
                least(public.day_start_epoch_tz((select day from d) + 1, (select tz from pz)),
                      public.day_start_epoch_tz((select day from d), (select tz from pz)) + 86400) as t1),
  raw as (
    select t.sn, ((t.ts - (select t0 from lo)) / 300)::int as bkt, t.ts, t.ac_c, t.dc_c, t.vac_v, t.fac_hz, t.grid_fac_hz
      from public.inverter_history t, lo
     where t.plant_id = (select id from pl) and t.ts >= lo.t0 and t.ts < lo.t1
  ),
  fromraw as (
    select sn, bkt, count(*)::int as n, count(dc_c)::int as dcn,
           max(ac_c) as ac, max(dc_c) as dc, min(dc_c) as dcmin,
           min(vac_v) as vmin, max(vac_v) as vmax,
           (array_agg(vac_v order by ts desc) filter (where vac_v is not null))[1] as v,
           min(fac_hz) as fmin, max(fac_hz) as fmax,
           min(grid_fac_hz) as gmin, max(grid_fac_hz) as gmax
      from raw group by sn, bkt
  ),
  b as (
    select * from fromraw
    union all
    -- past the 8 days of raw samples: the inverter's blocks (SOLAR-790 plan 2: plants.inverter_5m), a block
    -- with a temperature or the output side; n: one sample, its last volts the block's highest
    select f.sn, ((f.ts - (select t0 from lo)) / 300)::int, 1, case when f.dc_c_max is null then 0 else 1 end,
           f.ac_c_max, f.dc_c_max, f.dc_c_min, f.out_v_min, f.out_v_max, f.out_v_max,
           f.out_hz_min, f.out_hz_max, f.grid_hz_min, f.grid_hz_max
      from plants.inverter_5m f, lo
     where f.plant_id = (select id from pl) and f.ts >= lo.t0 and f.ts < lo.t1 and f.sn <> ''
       and (f.ac_c_max is not null or f.dc_c_max is not null or f.out_v_min is not null or f.out_hz_min is not null)
       and not exists (select 1 from fromraw r
                        where r.sn = f.sn and r.bkt = ((f.ts - lo.t0) / 300)::int)
  ),
  sns as (
    select r.sn, coalesce(nullif(m.alias, ''), r.sn) as alias,
           -- a DC sensor that never moves is absent (the parents' read 25 C flat)
           (select sum(x.dcn) > 1 and min(x.dcmin) = max(x.dc) from b x where x.sn = r.sn) as dc_flat
      from (select distinct sn from b) r left join plants.meta_info m on m.sn = r.sn
  ),
  hot as (select plants.inv_hot() as h),
  -- each inverter's last temperature of the day, and whether it is hot (SOLAR-794: was the app's)
  nowt as (
    select distinct on (x.sn) x.sn, x.bkt, x.ac, case when not coalesce(s.dc_flat, false) then x.dc end as dc
      from b x join sns s on s.sn = x.sn where x.ac is not null order by x.sn, x.bkt desc
  ),
  -- the slots where any inverter's output was off, as runs [first, last] (SOLAR-818; was the app's)
  outs as (
    select distinct bkt from b where fmin < 10 or vmin < 50
  )
  select jsonb_build_object(
    'date', (select day from d)::text,
    'outRuns', coalesce((select jsonb_agg(jsonb_build_array(q.a, q.z) order by q.a)
                           from (select min(r.bkt) as a, max(r.bkt) as z
                                   from (select bkt, bkt - row_number() over (order by bkt) as k from outs where bkt between 0 and 287) r
                                  group by r.k) q), '[]'::jsonb),
    'inverters', coalesce((select jsonb_agg(jsonb_build_object(
        'sn', s.sn, 'alias', s.alias,
        'dcFlat', s.dc_flat,
        'last', (select public._hm(max(bkt)) from b x where x.sn = s.sn),
        -- hot: the limits; temp.hot: the reading over its limit (AC first), else null
        'hot', (select h from hot),
        -- whole degrees, as shown (SOLAR-802); hot and the warmest inverter judged on the reading
        'temp', (select jsonb_build_object('ac', round(n.ac::numeric), 'dc', round(n.dc::numeric), 'at', n.bkt * 5,
                          'warmest', n.sn = (select w.sn from nowt w order by w.ac desc, w.bkt desc, w.sn limit 1),
                          'hot', case when n.ac > (h.h->>'ac')::float8 then round(n.ac::numeric) when n.dc > (h.h->>'dc')::float8 then round(n.dc::numeric) end)
                   from nowt n, hot h where n.sn = s.sn),
        -- the inverter's output off (an off-grid plant's): 0 Hz or its terminal under 50 V in the bucket
        'points', (select jsonb_agg(jsonb_build_object('time', public._hm(g.i),
                     'ac', x.ac, 'dc', x.dc, 'vmin', x.vmin, 'vmax', x.vmax, 'v', x.v,
                     'fmin', x.fmin, 'fmax', x.fmax, 'gmin', x.gmin, 'gmax', x.gmax,
                     'outOff', x.fmin < 10 or x.vmin < 50) order by g.i)
                     from generate_series(0, 287) g(i) left join b x on x.sn = s.sn and x.bkt = g.i)
      ) order by s.alias) from sns s), '[]'::jsonb))
$function$;


CREATE OR REPLACE FUNCTION history.has_extras(p_plant bigint, p_day date)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- a day's temperatures held: the AC side (the web host's day call has no DC TEMP, SOLAR-790), raw
  -- samples or past them the blocks' (SOLAR-790 plan 2)
  with b as (select public.day_start_epoch_tz(p_day, plants.tz(p_plant)) lo,
                    public.day_start_epoch_tz(p_day + 1, plants.tz(p_plant)) hi),
  inv as (select i.sn from plants.inverter_info i where i.plant_id = p_plant)
  select exists (select 1 from inv)
     and not exists (
       select 1 from inv, b
        where (select count(*) from public.inverter_history h
                where h.plant_id = p_plant and h.sn = inv.sn and h.ts >= b.lo and h.ts < b.hi
                  and h.ac_c is not null) < 100
          and (select count(*) from plants.inverter_5m h
                where h.plant_id = p_plant and h.sn = inv.sn and h.ts >= b.lo and h.ts < b.hi
                  and h.ac_c_max is not null) < 100)
$function$;


CREATE OR REPLACE FUNCTION public.q_prune_inverter_history(p_plant bigint, p_days integer DEFAULT 8)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  cutoff bigint := ((extract(epoch from now())::bigint - p_days * 86400) / 300) * 300;
  n integer;
begin
  perform private.history_fence();                                         -- 0277
  if private.history_deleting(p_plant) then return 0; end if;
  -- the samples past the 8 days live on in the inverters' blocks (plants.inverter_5m: temperatures, output
  -- side, grid votes), made from them while they were here: no 5-minute copy (SOLAR-790 plan 2)
  with del as (
    delete from public.inverter_history
     where plant_id = p_plant and ts < cutoff
    returning 1)
  select count(*) into n from del;
  return n;
end $function$;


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
    -- (public.agg_minute, agg_5m and readings_5m are gone: SOLAR-790 plan 3b, plan 2; the blocks keep
    -- the brand's sign, and the plant's decision is applied where they are read)
  end if;

  update public.plant_config
     set batt_positive_means = detected, batt_sign_source = 'detected', batt_sign_updated_at = now()
   where plant_id = p_plant;

  return jsonb_build_object('plant', p_plant, 'detected', detected, 'was', used,
                            'votes', jsonb_build_object('charging', votes_c, 'discharging', votes_d),
                            'flipped', jsonb_build_object('readings', n_read),
                            'decided', true);
end $function$;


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
    foreach t in array array['plants.feed_minute', 'public.inverter_history', 'public.plant_energy',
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


drop table public.readings_5m;
drop table public.strings_5m;
drop table public.agg_5m;
drop table public.agg_minute;
drop table public.inverter_history_5m;

commit;
