-- SOLAR-937: alerts name inverters as Equipment does (SOLAR-936, pick 5): "Inverter 1", "Inverter 2"
-- in the list's order, or the owner's own name; never the serial. private.inv_list is the one rule
-- (main first by parallel role when every inverter has one, SOLAR-938; else the brand's order):
-- api_equipment sends it as each inverter's `name` (the app shows that), and every alert that names
-- an inverter writes it (bank_drift, string_dead/back, logger_stale/back, the No readings email's
-- list). A string alert on a one-inverter plant names no inverter, as the page words it. Rows
-- already written keep their words.

CREATE OR REPLACE FUNCTION private.inv_list(p_plant bigint)
 RETURNS TABLE(sn text, name text, k bigint, n bigint)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  -- The plant's inverters as Equipment lists and names them (SOLAR-937), the one rule alerts and the
  -- app use: by parallel role, main first, when every one has a role the app names (model M1, S2-S4,
  -- SOLAR-938), else the brand's order (ord, then serial). name: the owner's own, else "Inverter k".
  with x as (
    select i.sn, o.alias, o.ord, o.model,
           bool_and(coalesce(o.model ~ '^(M1|S[2-4])$', false)) over () as roles
      from plants.inverter_info i left join plants.meta_info o on o.sn = i.sn
     where i.plant_id = p_plant
  ), y as (
    select x.*, row_number() over (order by case when x.roles then substr(x.model, 2, 1)::int end, coalesce(x.ord, 9999), x.sn) as k,
           count(*) over () as n
      from x
  )
  select y.sn, coalesce(nullif(nullif(y.alias, ''), y.sn), 'Inverter ' || y.k), y.k, y.n from y
$function$;

CREATE OR REPLACE FUNCTION private.inv_name(p_plant bigint, p_sn text, p_lone boolean DEFAULT true)
 RETURNS text
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  -- One inverter's name from private.inv_list (SOLAR-937); one no longer on the plant: its own name,
  -- else its serial. p_lone false: null on a one-inverter plant, where a line never names it (string alerts);
  -- one no longer listed counts the plant as it is now.
  select case when p_lone or coalesce(l.n, (select count(*) from plants.inverter_info i where i.plant_id = p_plant)) > 1
              then coalesce(l.name, nullif(nullif(m.alias, ''), p_sn), 'Inverter ' || p_sn) end
    from (select 1) one
    left join private.inv_list(p_plant) l on l.sn = p_sn
    left join plants.meta_info m on m.sn = p_sn
$function$;

revoke all on function private.inv_list(bigint), private.inv_name(bigint, text, boolean) from public, anon, authenticated;

drop function public.email_plant_inverters(bigint);
CREATE OR REPLACE FUNCTION public.email_plant_inverters(p_plant bigint)
 RETURNS TABLE(sn text, name text, last_dev bigint)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- in Equipment's order, each by its name there (SOLAR-937)
  select l.sn, l.name, s.last_dev
    from private.inv_list(p_plant) l
    left join private.inverter_alert_state s on s.plant_id = p_plant and s.sn = l.sn
   order by l.k
$function$;

revoke all on function public.email_plant_inverters(bigint) from public, anon, authenticated;
grant execute on function public.email_plant_inverters(bigint) to service_role;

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
             'sn', r.sn, 'alias', coalesce(m.alias, r.sn), 'name', l.name, 'k', l.k, 'model', m.model, 'status', r.status, 'gsn', m.gsn,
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
      from r left join plants.meta_info m on m.sn = r.sn left join private.inv_list(v_plant) l on l.sn = r.sn left join st on st.sn = r.sn left join st5 on st5.sn = r.sn left join tp on tp.sn = r.sn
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

CREATE OR REPLACE FUNCTION private.email_plant_apply(p_plant bigint, p_ts bigint, f jsonb)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
declare
  s private.plant_alert_state;
  present boolean := (f->>'present')::boolean;
  dev bigint := (f->>'dev')::bigint;
  temp numeric := (f->>'temp')::numeric;
  spread numeric := (f->>'spread')::numeric;
  k text;
  off jsonb;                                                                     -- 0164
  lvl int;                                                                       -- SOLAR-862
  reserve double precision;
  soc int;
begin
  insert into private.plant_alert_state (plant_id) values (p_plant) on conflict do nothing;
  select * into s from private.plant_alert_state where plant_id = p_plant for update;
  if s.stepped_ts is not null and p_ts <= s.stepped_ts then return; end if;

  -- Grid. Unknown minutes (no voltage reported) are skipped. Off and back each on the first
  -- known minute that says so (SOLAR-727; was 3 minutes off, 5 back).
  if present is not null then
    if present is distinct from s.grid_run_on then
      s.grid_run_on := present; s.grid_run_n := 1; s.grid_run_start := p_ts;
    else
      s.grid_run_n := s.grid_run_n + 1;
    end if;
    if s.grid_on is distinct from s.grid_run_on
       and s.grid_run_n >= 1 then
      if s.grid_on is null then
        null;                                       -- first state seen: taken silently
      elsif not s.grid_run_on then
        -- G4 (SOLAR-705): never for an off-grid plant, or one with "Uses the grid" off
        if not exists (select 1 from plants.now n where n.plant = p_plant
                        and (n.answer->'grid'->>'kind' = 'off_grid' or n.answer->'grid'->>'uses' = 'false')) then
          k := 'grid_down:' || p_plant || ':' || s.grid_run_start;
          off := coalesce(private.outage_start(p_plant, s.grid_run_start),          -- SOLAR-816
                        jsonb_build_object('since', s.grid_run_start));
          perform private.email_enqueue_plant(p_plant, 'grid_down', k, off || jsonb_build_object(   -- 0164
            'chargePct', public.soc_at(p_plant, p_ts)));
          s.grid_off_key := k;
          s.grid_run_start := (off->>'since')::bigint;                                 -- 0164: grid back counts from here
        end if;
      elsif s.grid_off_key is not null then
        -- SOLAR-835: since and from saved here, so the bell shows them as sent (it worked them out on every
        -- read); the bell shows its Grid off with these too, so Off minutes that landed late move both,
        -- from the minute the outage was seen (the number in its Grid off's key), as 0406 did for older ones
        off := private.outage_start(p_plant, coalesce(substring(s.grid_off_key from '^grid_down:[0-9]+:([0-9]+)$')::bigint, s.grid_since));  -- SOLAR-816
        -- with no grid minute known: the start its Grid off saved, else the one seen then
        perform private.email_enqueue_plant(p_plant, 'grid_back', 'grid_back:' || p_plant || ':' || split_part(s.grid_off_key, ':', 3),  -- SOLAR-816: its own outage's
          coalesce(off,
                   (select jsonb_strip_nulls(jsonb_build_object('since', d.data->'since', 'from', d.data->'from'))
                      from public.email_queue d where d.key = s.grid_off_key and d.kind = 'grid_down' and d.data ? 'since'
                     order by d.id limit 1),
                   jsonb_build_object('since', s.grid_since)) || jsonb_build_object('at', s.grid_run_start), s.grid_off_key);
        s.grid_off_key := null;
      end if;
      s.grid_on := s.grid_run_on; s.grid_since := s.grid_run_start;
    end if;
  end if;

  -- Readings: SunSynk's own clock, the newest device_time on the plant this minute.
  -- While stale, back on the first new reading (SOLAR-727, was 15 min of steady readings).
  -- new_ts: the minute it reached us, which the sweep counts from.
  if dev is not null and dev > coalesce(s.last_dev, 0) then
    if s.stale then
      if s.stale_key is not null then
        perform private.email_enqueue_plant(p_plant, 'logger_back', 'logger_back:' || substr(s.stale_key, 14),
          jsonb_build_object('since', split_part(s.stale_key, ':', 3)::bigint, 'at', dev), s.stale_key);
      end if;
      s.stale := false; s.stale_key := null; s.stale_clear_at := null;
    end if;
    s.last_dev := dev;
    s.new_ts := p_ts;
  end if;

  -- Battery temperature: the hottest inverter this minute, hot by plants.batt_temp_word (over 45 C,
  -- unrounded, as the app shows it), on the first such minute. Ends on the first minute at 43 C or below
  -- (SOLAR-727; was 3 minutes in a row, and 15 min at 43 C).
  if (f->>'has_batt')::boolean and temp is not null then
    s.hot_run_n := case when plants.batt_temp_word(temp::float8) is distinct from 'hot' then 0
                        when p_ts - coalesce(s.hot_at, 0) <= 120 then s.hot_run_n + 1 else 1 end;
    s.hot_temp := round(temp); s.hot_at := p_ts;
    if not s.hot and s.hot_run_n >= 1 then
      s.hot := true; s.hot_since := p_ts; s.hot_n := 1; s.hot_sent_at := now(); s.hot_clear_at := null;
      perform private.email_enqueue_plant(p_plant, 'batt_hot', 'batt_hot:' || p_plant || ':' || s.hot_since || ':1',
        jsonb_build_object('at', p_ts, 'tempC', round(temp), 'limitC', plants.batt_hot_c()));
    elsif s.hot and temp <= 43 then
      s.hot_clear_at := coalesce(s.hot_clear_at, p_ts);
      if true then                                -- SOLAR-727: no 15 min wait
        perform private.email_enqueue_plant(p_plant, 'batt_hot_back', 'batt_hot_back:' || p_plant || ':' || s.hot_since,
          jsonb_build_object('since', s.hot_since, 'at', s.hot_clear_at, 'tempC', round(temp)),
          'batt_hot:' || p_plant || ':' || s.hot_since || ':1');
        s.hot := false; s.hot_clear_at := null;
      end if;
    elsif s.hot then
      s.hot_clear_at := null;
    end if;
  end if;

  -- Charge spread between inverters' own batteries: uneven on the first minute 10 points
  -- apart, even on the first under 8 (SOLAR-727; was 60 min and 15 min).
  if (f->>'has_batt')::boolean and not (f->>'shared')::boolean then
    if spread is not null then
      if spread >= 10 then
        s.drift_run_start := coalesce(s.drift_run_start, p_ts);
        s.drift_clear_at := null;
        s.drift_banks := (select jsonb_agg(jsonb_build_object('name', coalesce(l.name, private.inv_name(p_plant, r.sn)),
                                                              'chargePct', round(r.batt_soc)::int) order by l.k nulls last, r.sn)
                            from public.readings r left join private.inv_list(p_plant) l on l.sn = r.sn
                           where r.plant_id = p_plant and r.ts = p_ts and r.batt_soc between 1 and 100);
        if not s.drift then
          s.drift := true; s.drift_since := s.drift_run_start; s.drift_n := 1; s.drift_sent_at := now();
          perform private.email_enqueue_plant(p_plant, 'bank_drift', 'bank_drift:' || p_plant || ':' || s.drift_since || ':1',
            jsonb_build_object('since', s.drift_since, 'banks', s.drift_banks));
        end if;
      else
        s.drift_run_start := null;
        if s.drift and spread < 8 then
          s.drift_clear_at := coalesce(s.drift_clear_at, p_ts);
          if true then                            -- SOLAR-727: no 15 min wait
            perform private.email_enqueue_plant(p_plant, 'bank_drift_back', 'bank_drift_back:' || p_plant || ':' || s.drift_since,
              jsonb_build_object('since', s.drift_since, 'at', s.drift_clear_at,
                'banks', (select jsonb_agg(jsonb_build_object('name', coalesce(l.name, private.inv_name(p_plant, r.sn)),
                                                              'chargePct', round(r.batt_soc)::int) order by l.k nulls last, r.sn)
                            from public.readings r left join private.inv_list(p_plant) l on l.sn = r.sn
                           where r.plant_id = p_plant and r.ts = p_ts and r.batt_soc between 1 and 100)),
              'bank_drift:' || p_plant || ':' || s.drift_since || ':1');
            s.drift := false; s.drift_clear_at := null;
          end if;
        elsif s.drift then
          s.drift_clear_at := null;
        end if;
      end if;
    end if;
  elsif s.drift or s.drift_run_start is not null then
    s.drift := false; s.drift_run_start := null; s.drift_clear_at := null;
  end if;

  -- SOLAR-862: low battery at the owner's level (plant_config.battery_alert_pct; null: off). Sent once
  -- when the charge drops below it, again only after it climbs back to the level + 5, so a charge
  -- hovering at the line sends once. Read only from this minute's own readings that were read this
  -- time (not carried) from an upload made in the last 15 min (the poller re-reads an old upload
  -- uncarried during an outage), only for a minute in the last 15 and with the logger not stale: an
  -- older minute (a catch-up) or a quiet logger neither sends nor moves the state. Time left: Live's,
  -- to the reserve, when Live was built within 3 min of this minute at the same charge and above the
  -- reserve (plants.now_build); none is guessed here.
  select c.battery_alert_pct, c.battery_reserve_pct into lvl, reserve from plants.settings c where c.plant_id = p_plant;
  if lvl is null or not coalesce((f->>'has_batt')::boolean, false) then
    s.batt_low := false;
  elsif p_ts > extract(epoch from now()) - 900 and not s.stale then
    select round(avg(r.batt_soc)::numeric)::int into soc
      from public.readings r
     where r.plant_id = p_plant and r.ts = p_ts and not r.carried and r.batt_soc > 0
       and private.device_ts(r.device_time) at time zone plants.tz(p_plant) > to_timestamp(p_ts - 900);
    if soc is not null and not s.batt_low and soc < lvl then
      s.batt_low := true;
      perform private.email_enqueue_plant(p_plant, 'battery_low', 'battery_low:' || p_plant || ':' || p_ts,
        jsonb_build_object('at', p_ts, 'chargePct', soc, 'levelPct', lvl, 'reservePct', reserve,
          'toEmpty', (select (n.answer->'battery'->>'toEmpty')::int from plants.now n
                       where n.plant = p_plant and abs(extract(epoch from n.built_at) - p_ts) <= 180
                         and (n.answer->'battery'->>'toEmpty')::int > 0 and soc > coalesce(reserve, 0)
                         and abs((n.answer->'battery'->>'soc')::numeric - soc) <= 1)));
    elsif soc is not null and s.batt_low and soc >= lvl + 5 then
      s.batt_low := false;
    end if;
  end if;

  s.stepped_ts := p_ts;
  update private.plant_alert_state set
    grid_on = s.grid_on, grid_since = s.grid_since, grid_off_key = s.grid_off_key,
    grid_run_on = s.grid_run_on, grid_run_n = s.grid_run_n, grid_run_start = s.grid_run_start,
    last_dev = s.last_dev, new_ts = s.new_ts, stale = s.stale, stale_key = s.stale_key, stale_clear_at = s.stale_clear_at,
    hot = s.hot, hot_since = s.hot_since, hot_temp = s.hot_temp, hot_at = s.hot_at, hot_sent_at = s.hot_sent_at, hot_n = s.hot_n,
    hot_run_n = s.hot_run_n, hot_clear_at = s.hot_clear_at,
    drift = s.drift, drift_run_start = s.drift_run_start, drift_since = s.drift_since, drift_banks = s.drift_banks,
    drift_sent_at = s.drift_sent_at, drift_n = s.drift_n, drift_clear_at = s.drift_clear_at, stepped_ts = s.stepped_ts,
    batt_low = s.batt_low
  where plant_id = p_plant;
end $function$;

CREATE OR REPLACE FUNCTION public.email_poll_step(p_ts bigint, p_outcomes jsonb, p_plants bigint[])
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
declare
  todo bigint[];
  r record;
  failed jsonb := '[]'::jsonb;
begin
  perform public.login_outcomes(p_outcomes);   -- the reader records outcomes itself now (R18)

  -- Plants with config (purged ones have none) not already stepped for this minute.
  -- The rows stay locked to the end, so a link kick polling the same account in the
  -- same minute waits here and then finds them stepped: strings are counted once.
  insert into private.plant_alert_state (plant_id)
  select c.plant_id from plants.settings c where c.plant_id = any (coalesce(p_plants, '{}')) order by 1
  on conflict do nothing;
  select coalesce(array_agg(x.plant_id), '{}') into todo
    from (select s.plant_id from private.plant_alert_state s
           where s.plant_id = any (coalesce(p_plants, '{}')) and (s.stepped_ts is null or s.stepped_ts < p_ts)
           order by s.plant_id for update) x;

  -- Strings, all plants at once: a string with voltage is alive; one under 1.5 V and
  -- 5 W while another string on the plant makes over 200 W counts a dead sample, but
  -- only once the string itself has made over 200 W (an input with no panels never
  -- has; SOLAR-188). A string on another inverter counts only when both inverters
  -- reported in the last 10 min (poll carries an inverter's strings for 5 runs), so an
  -- inverter's only used string can stop and be seen (0231, SOLAR-613). A dead string
  -- is back on its first minute with voltage (clear_at; SOLAR-727, was 15 min).
  insert into private.string_alert_state as st (plant_id, sn, no, last_alive, dead_n, made_power)
  with fresh as (
    select x.plant_id, x.sn
      from public.readings x join plants.settings c on c.plant_id = x.plant_id
     where x.plant_id = any (todo) and x.ts = p_ts and private.device_ts(x.device_time) is not null
     group by x.plant_id, x.sn
    having max(extract(epoch from (private.device_ts(x.device_time) at time zone plants.tz(c.plant_id)))::bigint) >= p_ts - 600
  )
  select x.plant_id, x.sn, x.no, case when x.alive then p_ts end, 0, x.made
    from (select s.plant_id, s.sn, s.no, coalesce(s.volt_v, 0) >= 1.5 as alive,
                 coalesce(s.power_w, 0) > 200 as made,
                 coalesce(s.volt_v, 0) < 1.5 and coalesce(s.power_w, 0) < 5
                   and exists (select 1 from public.strings o where o.plant_id = s.plant_id and o.ts = p_ts
                                  and (o.sn, o.no) <> (s.sn, s.no) and coalesce(o.power_w, 0) > 200
                                  and (o.sn = s.sn
                                       or (exists (select 1 from fresh f where f.plant_id = s.plant_id and f.sn = s.sn)
                                           and exists (select 1 from fresh f where f.plant_id = o.plant_id and f.sn = o.sn)))) as dead_in_sun
            from public.strings s
           where s.plant_id = any (todo) and s.ts = p_ts) x
   where x.alive or x.dead_in_sun
  on conflict (plant_id, sn, no) do update set
    last_alive = coalesce(excluded.last_alive, st.last_alive),
    made_power = st.made_power or excluded.made_power,
    dead_n     = case when excluded.last_alive is not null or not st.made_power then 0
                      when st.dead then st.dead_n else st.dead_n + 1 end,
    clear_at   = case when st.dead and excluded.last_alive is not null then coalesce(st.clear_at, excluded.last_alive) end;
  -- A string dead in the sun on one sample: one email each (SOLAR-727, was 12 samples). When every string that has
  -- made power on an inverter stops in the same minute, that is one email for the
  -- inverter ("Strings 1 and 2"), kept on its lowest string; the others are marked with
  -- group_no and come back without an email of their own (0231).
  for r in
    with due as (
      select a.plant_id, a.sn, a.no, coalesce(a.last_alive + 60, p_ts - 900) as since,
             -- SOLAR-727: back quietly in another string's email that is still open: dies again
             -- in it, with no email of its own
             (a.group_no is not null and a.group_no <> a.no and exists (
                select 1 from private.string_alert_state h
                 where h.plant_id = a.plant_id and h.sn = a.sn and h.no = a.group_no and h.dead)) as in_open
        from private.string_alert_state a
       where a.plant_id = any (todo) and not a.dead and a.dead_n >= 1
    ), inv as (
      select d.plant_id, d.sn, min(d.no) as first_no, count(*) as n,
             array_agg(d.no order by d.no) as nos
        from due d where not d.in_open group by d.plant_id, d.sn
    ), whole as (
      select i.* from inv i
       where i.n >= 2
         and i.n = (select count(*) from private.string_alert_state a
                     where a.plant_id = i.plant_id and a.sn = i.sn and a.made_power and not a.dead)
    )
    select d.plant_id, d.sn, d.no, d.since, d.in_open, w.first_no, w.nos
      from due d left join whole w on w.plant_id = d.plant_id and w.sn = d.sn
      left join plants.meta_info m on m.sn = d.sn
     order by d.plant_id, m.ord nulls last, d.sn, d.no
  loop
    if r.in_open then
      update private.string_alert_state set dead = true, dead_since = r.since, clear_at = null
       where plant_id = r.plant_id and sn = r.sn and no = r.no;
      continue;
    end if;
    if r.first_no is null or r.first_no = r.no then
      -- strings left pointing here by an older email are free of it now
      update private.string_alert_state set group_no = null
       where plant_id = r.plant_id and sn = r.sn and group_no = r.no and no <> r.no and not dead;
    end if;
    update private.string_alert_state set dead = true, dead_since = r.since, sent_at = now(), n = 1, clear_at = null,
                                          group_no = r.first_no
     where plant_id = r.plant_id and sn = r.sn and no = r.no;
    if r.first_no is null or r.first_no = r.no then
      perform private.email_enqueue_plant(r.plant_id, 'string_dead',
        'string_dead:' || r.plant_id || ':' || r.sn || ':' || r.no || ':' || r.since || ':1',
        jsonb_build_object('string', private.string_names(coalesce(r.nos, array[r.no])), 'inverter', private.inv_name(r.plant_id, r.sn, false), 'since', r.since));
    end if;
  end loop;
  -- Dead strings with voltage again: one "back" each, on that minute (SOLAR-727, was 15 min). It goes on a minute with
  -- voltage, so one stray sample before nightfall cannot send it overnight. A string
  -- that went in another string's email comes back quietly; the one that held the
  -- email waits for all of them, then names every one (0231).
  for r in
    select a.plant_id, a.sn, a.no, a.dead_since, a.clear_at, a.group_no,
           (select array_agg(g.no order by g.no) from private.string_alert_state g
             where g.plant_id = a.plant_id and g.sn = a.sn and g.group_no = a.no) as nos
      from private.string_alert_state a left join plants.meta_info m on m.sn = a.sn
     where a.plant_id = any (todo) and a.dead and a.clear_at is not null and a.last_alive = p_ts
       -- an email's holder waits until every string in it is back (0231)
       and not exists (select 1 from private.string_alert_state g
                        where g.plant_id = a.plant_id and g.sn = a.sn and g.group_no = a.no and g.no <> a.no and g.dead
                          and not (g.clear_at is not null and g.last_alive = p_ts))
     order by a.plant_id, m.ord nulls last, a.sn, a.no
  loop
    -- a string that went in another's email keeps group_no while that one is still
    -- off, so its "back" names this string too
    update private.string_alert_state a
       set dead = false, dead_n = 0, clear_at = null,
           group_no = case when a.group_no <> a.no and exists (
                             select 1 from private.string_alert_state h
                              where h.plant_id = a.plant_id and h.sn = a.sn and h.no = a.group_no and h.dead)
                           then a.group_no end
     where a.plant_id = r.plant_id and a.sn = r.sn and a.no = r.no;
    if r.group_no is null or r.group_no = r.no then
      update private.string_alert_state set group_no = null
       where plant_id = r.plant_id and sn = r.sn and group_no = r.no and not dead;
      perform private.email_enqueue_plant(r.plant_id, 'string_back',
        'string_back:' || r.plant_id || ':' || r.sn || ':' || r.no || ':' || r.dead_since,
        jsonb_build_object('string', private.string_names(coalesce(r.nos, array[r.no])), 'inverter', private.inv_name(r.plant_id, r.sn, false),
                           'since', r.dead_since, 'at', r.clear_at),
        'string_dead:' || r.plant_id || ':' || r.sn || ':' || r.no || ':' || r.dead_since || ':1');
    end if;
  end loop;

  -- Each inverter's own newest reading (0119). One that was quiet gets its Readings
  -- back on its first new reading (SOLAR-727).
  for r in
    with d as (
      select x.plant_id, x.sn,
             max(extract(epoch from (private.device_ts(x.device_time) at time zone plants.tz(c.plant_id)))::bigint) as dev
        from public.readings x join plants.settings c on c.plant_id = x.plant_id
       where x.plant_id = any (todo) and x.ts = p_ts and private.device_ts(x.device_time) is not null
       group by x.plant_id, x.sn
    )
    select d.plant_id, d.sn, d.dev, s.last_dev as prev, s.stale, s.stale_key, s.clear_at
      from d left join private.inverter_alert_state s on s.plant_id = d.plant_id and s.sn = d.sn
  loop
    if r.prev is null then
      insert into private.inverter_alert_state as s (plant_id, sn, last_dev, new_ts) values (r.plant_id, r.sn, r.dev, p_ts)
      on conflict (plant_id, sn) do update set last_dev = greatest(s.last_dev, excluded.last_dev), new_ts = excluded.new_ts;
    elsif r.dev > r.prev then
      -- the row as it is now, locked: a sweep may have marked it quiet since the read above
      select a.stale, a.stale_key into r.stale, r.stale_key from private.inverter_alert_state a
       where a.plant_id = r.plant_id and a.sn = r.sn for update;
      -- SOLAR-727: back on the first new reading (was 15 min of steady readings). new_ts: the
      -- minute it reached us, which the sweep's "No readings" counts from (the inverter's own
      -- clock can be off). upload_s: the smaller of the last two gaps of 45 s to 15 min, its upload
      -- pace (a shorter gap is a clock fix).
      if r.stale then
        perform private.email_enqueue_plant(r.plant_id, 'logger_back', 'logger_back:' || substr(r.stale_key, 14),
          jsonb_build_object('since', regexp_replace(r.stale_key, '^.*:', '')::bigint, 'at', r.dev,
                             'inverter', private.inv_name(r.plant_id, r.sn)),
          r.stale_key);
      end if;
      update private.inverter_alert_state a
         set last_dev = r.dev, new_ts = p_ts, stale = false, stale_key = null, clear_at = null,
             upload_s = case when r.dev - r.prev between 45 and 900 then least(r.dev - r.prev, coalesce(a.gap_s, r.dev - r.prev)) else a.upload_s end,
             gap_s = case when r.dev - r.prev between 45 and 900 then r.dev - r.prev else a.gap_s end
       where a.plant_id = r.plant_id and a.sn = r.sn;
    end if;
  end loop;

  -- Everything else from one read of the minute's readings. Grid present is the one
  -- grid rule's minute (private.grid_minutes, SOLAR-705 G2); null when it says nothing.
  for r in
    with rd as (
      select x.plant_id, x.sn, x.device_time, x.grid_volt_v, x.batt_temp_c, x.batt_soc
        from public.readings x where x.plant_id = any (todo) and x.ts = p_ts
    )
    select c.plant_id, jsonb_build_object(
             'present', (select g.present from private.grid_minutes(c.plant_id, p_ts, p_ts + 60) g where g.ts = p_ts),
             'dev', max(extract(epoch from (private.device_ts(rd.device_time) at time zone plants.tz(c.plant_id)))::bigint),
             -- SOLAR-727: each inverter's newest reading of the last 2 minutes, so one missing from
             -- a part-failed minute does not read as the battery cooling
             'temp', (select max(plants.batt_temp(t.batt_temp_c)) from (
                        select distinct on (x.sn) x.batt_temp_c from public.readings x
                         where x.plant_id = c.plant_id and x.ts between p_ts - 120 and p_ts
                         order by x.sn, x.ts desc) t),
             'spread', case when count(distinct rd.sn) filter (where rd.batt_soc between 1 and 100) >= 2
                            then max(rd.batt_soc) filter (where rd.batt_soc between 1 and 100)
                               - min(rd.batt_soc) filter (where rd.batt_soc between 1 and 100) end,
             'has_batt', coalesce(c.has_battery, true),
             'shared', coalesce(c.battery_banks = 'shared', false)) as f
      from plants.settings c
      join rd on rd.plant_id = c.plant_id
     where c.plant_id = any (todo)
     group by c.plant_id, c.has_battery, c.battery_banks
  loop
    begin
      perform private.email_plant_apply(r.plant_id, p_ts, r.f);
    exception when others then
      failed := failed || jsonb_build_object('plant', r.plant_id, 'error', sqlerrm);
    end;
  end loop;
  return jsonb_build_object('plants', coalesce(array_length(todo, 1), 0), 'failed', failed);
end $function$;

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
       where a.status = 'ok' and a.last_try = 'ok' and a.last_try_at > now() - interval '3 minutes'
         -- SOLAR-902: nor for 60 min (plants.quiet's window) after the login that reads it (own or
         -- share) came back. The plant's "reconnected" ends at the first reading, but a slave inverter
         -- uploads every 5 min, so its gap from the refused time read as quiet. A gap that starts
         -- after the reconnect can't reach 60 min inside this window. While refused, the login isn't
         -- 'ok' here.
         and not coalesce(a.reconnected_at > now() - interval '60 minutes', false);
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
      select i.plant_id, i.sn, i.last_dev, private.inv_name(i.plant_id, i.sn) as inverter
        from private.inverter_alert_state i
        join private.plant_alert_state s on s.plant_id = i.plant_id
        join unnest(rd_plant) as t(plant) on t.plant = i.plant_id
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

