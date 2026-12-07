-- SOLAR-794 A: one fixture, what each place a figure is shown reads for it. Not run on its own:
-- scripts/figures-across.mjs runs it after the helpers at the top of plant-state-journey-tests.sql, in
-- one transaction it rolls back, and compares the lines it prints (label TAB json).
-- Plants of 1, 2 and 3 inverters, at R3.20/kWh (the 3-inverter one at R0.50: saved from R1,000 to R9,999). D is today at the plant (or a day or two back, below). Minutes on D-4, D-2 and
-- D-1, none on D-3 (a part month); the brand's day rows for D-70 to D-11 (25 kWh solar, 60 kWh home,
-- 5 kWh bought a day: over 1,000 kWh and R10,000 together). Also the brand's month rows two and
-- three months back with no day rows under them (audit item 3, SOLAR-790). Each day: 1,000 W of solar for 261 minutes from 08:00 (4.35 kWh, a rounding
-- tie), 500 W home all day; on D-1 the grid goes off at 23:50 (a late outage) and the battery
-- carries the home to midnight, and the last solar minute is 760 W (4.346 kWh, SOLAR-840). Built at 23:59:59 on D-1 and again at 00:00:30 on D (midnight).
-- The 2-inverter plant's readings carry the inverters' own lifetime counters, all but import
-- (SOLAR-795: lifetime is the counters, each where every inverter has one, else the rows), and on D-1
-- their battery day counters (SOLAR-715).
create temp table t_across (n serial, label text, j jsonb);

create function pg_temp.brand_days(p bigint, f date, g date) returns void language sql as $$
  insert into public.plant_energy (plant_id, bucket, period, pv_kwh, load_kwh, imp_kwh, exp_kwh, chg_kwh, dischg_kwh, synced_at)
  select p, 'day', x::date, 25, 60, 5, 0, 4, 4, x + interval '30 hours' from generate_series(f, g, interval '1 day') x
  on conflict do nothing $$;

create function pg_temp.month_row(p bigint, f date, pv float8) returns void language sql as $$
  insert into public.plant_energy (plant_id, bucket, period, pv_kwh, load_kwh, imp_kwh, exp_kwh, chg_kwh, dischg_kwh, synced_at)
  values (p, 'month', f, pv, pv * 0.8, pv * 0.11, 0, 60.5, 55.25, now()) on conflict do nothing $$;

create function pg_temp.minutes(p bigint, k int, d date, outage boolean) returns void language plpgsql as $$
declare lo bigint := public.day_start_epoch_tz(d, plants.tz(p));
begin
  set local session_replication_role = replica;
  insert into pg_temp.fix_minute (plant_id, ts, pv_w, load_w, batt_w, grid_w, soc, source)
  select p, lo + m * 60, w.pv, 500, w.batt, 500 - w.pv - w.batt, 60, 'poller'
    from generate_series(0, 1439) m
    -- SOLAR-840: on D-1 the last solar minute is 760 W, so the day's solar is 4.346 kWh: to 0.01 it
    -- was 4.35 and read 4.4 at 23:59:59, the day row 4.3 after midnight
    cross join lateral (select case when outage and m = 740 then 760 when m >= 480 and m < 741 then 1000 else 0 end as pv,
                               case when outage and m >= 1430 then 500 else 0 end as batt) w
  on conflict do nothing;
  insert into public.readings (plant_id, sn, ts, device_time, status, grid_volt_v, pv_w, load_w, grid_w, batt_w, batt_soc, carried)
  select p, 'A' || p || '-' || g, a.ts, to_char(to_timestamp(a.ts) at time zone plants.tz(p), 'YYYY-MM-DD HH24:MI:SS'), 1,
         case when a.batt_w > 0 then 0 else 231 end, a.pv_w / k, a.load_w / k, a.grid_w / k, a.batt_w / k, 60, false
    from pg_temp.fix_minute a, generate_series(1, k) g
   where a.plant_id = p and a.ts >= lo and a.ts < lo + 86400
  on conflict do nothing;
  set local session_replication_role = origin;
end $$;

-- each place's figures for one plant: the app's answer, the emails' reads, the export's rows
create function pg_temp.shown(what text, p bigint, t bigint) returns void language plpgsql as $$
declare d date := (to_timestamp(t) at time zone plants.tz(p))::date; u uuid; a jsonb;
begin
  update plants.now set built_at = '-infinity' where plant = p;
  perform plants.now_save(p, to_timestamp(t));
  select n.answer into a from plants.now n where n.plant = p;
  insert into t_across (label, j) values (what || ' app', a);
  -- SOLAR-715: Equipment's inverter rows for that answer
  if what = 'equipment' then
    select up.user_id into u from plants.user_plants up where up.plant_id = p limit 1;
    perform set_config('request.jwt.claims', jsonb_build_object('sub', u, 'role', 'authenticated')::text, true);
    insert into t_across (label, j) values ('equipment', jsonb_build_object('app', a, 'list', public.api_equipment(p)));
    perform set_config('request.jwt.claims', '', true);
  end if;
  if what = 'midnight' then
    insert into t_across (label, j)
    select what || ' email', jsonb_build_object(
             'week', public.period_figures(p, date_trunc('week', d)::date, d - 1),
             'month', public.period_figures(p, date_trunc('month', d)::date, d - 1),
             'year', public.period_figures(p, date_trunc('year', d)::date, d - 1),
             'lifetime', public.period_figures(p, date '2000-01-01', d - 1),
             'yesterday', public.period_figures(p, d - 1, d - 1),
             'days', (select jsonb_agg(to_jsonb(x)) from public.plant_days(p, d - 4, d - 1) x),
             'rate', (select c.tariff_import from public.plant_config c where c.plant_id = p),
             'counters', (select to_jsonb(c.life) from plants.inverter_counters(p, public.day_start_epoch_tz(d, plants.tz(p))) c));
    select up.user_id into u from plants.user_plants up where up.plant_id = p limit 1;
    perform set_config('request.jwt.claims', jsonb_build_object('sub', u, 'role', 'authenticated')::text, true);
    insert into t_across (label, j) values (what || ' export', to_jsonb(public.api_export(d - 1, d - 1, p)));
    -- SOLAR-715: yesterday's Where it went, as Solar, Home and Grid show a past day
    insert into t_across (label, j) values (what || ' where', public.where_it_went(p, d - 1));
    perform set_config('request.jwt.claims', '', true);
  end if;
end $$;

-- D is today, or a day or two back so it is neither a Monday nor a 1st: a period with no finished day
-- yet has no independence in the app and 0 in the emails, which says nothing about the figures
do $$ declare k int; p bigint; x date;
  d date := (select max(y)::date from generate_series(public.today_tz('Africa/Johannesburg') - 2, public.today_tz('Africa/Johannesburg'), interval '1 day') y
              where extract(isodow from y) > 1 and extract(day from y) > 1);
begin
  for k in 1..3 loop
    p := pg_temp.plant('across' || k, 'Across');
    perform pg_temp.inv(p, 'A' || p || '-' || g) from generate_series(1, k) g;
    set local session_replication_role = replica;   -- the setting without its trigger's build at the real clock
    update public.plant_config set tariff_import = case k when 3 then 0.5 else 3.2 end where plant_id = p;
    set local session_replication_role = origin;
    perform pg_temp.brand_days(p, d - 70, d - 11);
    perform pg_temp.days(p);
    perform pg_temp.month_row(p, (date_trunc('month', d) - interval '2 months')::date, 5000 + k);
    perform pg_temp.month_row(p, (date_trunc('month', d) - interval '3 months')::date, 4321.05 + k);
    foreach x in array array[d - 4, d - 2, d - 1] loop
      perform pg_temp.minutes(p, k, x, x = d - 1);
    end loop;
    delete from plants.now where plant = p;
    insert into t_across (label, j) values ('plant', jsonb_build_object('plant', p, 'inverters', k, 'day', d));
  end loop;
  -- SOLAR-715: the 2-inverter plant's own battery day counters on D-1 (each inverter in 0.05, out 0.1 kWh by
  -- its last row; the minutes say 0 in, 0.08 out), so yesterday's battery after midnight is today's at 23:59:59
  set local session_replication_role = replica;
  update public.readings r set batt_chg_today_kwh = 0.05, batt_dischg_today_kwh = case when r.batt_w > 0 then 0.1 else 0 end
   where r.plant_id = (select (j->>'plant')::bigint from t_across where label = 'plant' and (j->>'inverters')::int = 2)
     and r.ts >= public.day_start_epoch_tz(d - 1, plants.tz(r.plant_id)) and r.ts < public.day_start_epoch_tz(d, plants.tz(r.plant_id));
  set local session_replication_role = origin;
  perform plants.day_energy_run(100000);
  set local session_replication_role = replica;
  update public.readings r set pv_total_kwh = 4100.37, load_total_kwh = 9000.04, grid_export_total_kwh = 0,
                               batt_chg_total_kwh = 700.5, batt_dischg_total_kwh = 650.25
   where r.plant_id = (select (j->>'plant')::bigint from t_across where label = 'plant' and (j->>'inverters')::int = 2);
  set local session_replication_role = origin;
  for p in select (j->>'plant')::bigint from t_across where label = 'plant' order by n loop
    perform pg_temp.shown('late', p, public.day_start_epoch_tz(d, plants.tz(p)) - 1);
    perform pg_temp.shown('midnight', p, public.day_start_epoch_tz(d, plants.tz(p)) + 30);
  end loop;
end $$;

-- SOLAR-715: Equipment's inverter rows, on D-1 at 23:59:59 once D-1 has the blocks per inverter the
-- poller builds (Equipment shares the page's figures by them); last, so the figures above keep the
-- fixture's summed blocks
do $$ declare p bigint; k int; d date; lo bigint;
begin
  for p, k, d in select (j->>'plant')::bigint, (j->>'inverters')::int, (j->>'day')::date from t_across where label = 'plant' order by n loop
    lo := public.day_start_epoch_tz(d - 1, plants.tz(p));
    perform plants.spans_seen(p, 'A' || p || '-' || g, lo, lo + 86340) from generate_series(1, k) g;
    perform plants.blocks_build(p, lo, lo + 86400);
    perform pg_temp.shown('equipment', p, lo + 86399);
  end loop;
end $$;

select label, j from t_across order by n;
