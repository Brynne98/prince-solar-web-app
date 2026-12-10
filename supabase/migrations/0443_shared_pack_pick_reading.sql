-- SOLAR-926: a shared pack's rows are listed under the inverter that reads its sensor, picked on each
-- inverter's newest row. A stopped one (waiting since a reconnect, or not reporting) could win that
-- pick on its old row. Now the inverters reading now go first; none reading: all, as before. Size and
-- pack count still count every battery inverter: the batteries are still there when one stops. A shared
-- pack's second bank counts from any inverter's row, so a new pick does not change the count.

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
             -- on_time, late, waiting (SOLAR-899) or not_reporting, from the plant's answer the battery checks below read (SOLAR-802)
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
           -- one waiting since a reconnect (SOLAR-899) holds its old reading: not judged
           coalesce((select a.st->r.sn->>'state' from a), 'not_reporting') not in ('not_reporting', 'waiting') as reading
      from r left join plants.meta_info m on m.sn = r.sn
     where coalesce(m.number_of_batteries, 1) > 0 or r.batt_soc > 0
  ),
  sh as (select coalesce((select c.battery_banks = 'shared' from public.plant_cfg(v_plant) c), false) as shared),
  -- each bank an inverter reports (a second one only when it reads its charge), for its sensor (SOLAR-828)
  bk as (select bi.reading, b.no, b.soc, b.t from bi cross join lateral (values (1, bi.soc, bi.t), (2, bi.soc2, bi.t2)) b(no, soc, t)
          where b.no = 1 or bi.has2),
  -- a shared pack's rows under the inverter that reads its sensor (the slaves read -100); one whose
  -- answer came back empty this minute is likely it; else the first. Picked among the inverters
  -- reading now: a stopped one's old row does not win it (SOLAR-926); none reading, among all
  pk as (
    select bi.* from bi, sh where not sh.shared
    union all
    (select bi.* from bi, sh where sh.shared order by not bi.reading, bi.t is null, bi.t is null and bi.soc is not null, bi.ord, bi.sn limit 1)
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
      -- a shared pack's second bank from any inverter's row, not only the picked one's (SOLAR-926)
      'packs', coalesce((select case when sh.shared then case when bool_or(bi.two) then 2 else 1 end
                                     else sum(case when bi.two then 2 else 1 end) end from bi, sh group by sh.shared), 0),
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
