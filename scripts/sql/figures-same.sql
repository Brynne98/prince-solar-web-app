-- SOLAR-746, SOLAR-747: what scripts/figures-same.mjs runs twice and compares. Not run on its own:
-- it uses the helpers at the top of plant-state-journey-tests.sql and the transaction around it.
-- Every time is fixed (noon today, or a day to come where a function would use the real clock), and
-- the plants' ids are the same in both runs, as their 5-minute seconds come from them.
create temp table seq_was as select last_value, is_called from plants.plant_id_seq;
select setval('plants.plant_id_seq', 1747000000000, false);
create temp table t_out (n serial, label text, j jsonb);
create temp table t_rev (plant bigint primary key, rev text);

-- day tables for every day used
do $$ declare g date; lo bigint; d date := public.today_tz('Africa/Johannesburg'); begin
  for g in select distinct (x + o)::date from (values (d), (d + 5), ((date_trunc('week', d) + interval '7 days')::date), ((date_trunc('month', d) + interval '1 month')::date),
             ((date_trunc('year', d) + interval '1 year')::date), ((date_trunc('month', d) + interval '3 months')::date - 1), ((d - interval '1 month')::date), ((d - interval '1 year')::date),
             (date '2026-11-01'), (date '2026-10-25'), (date '2027-03-14'), (date '2027-03-28'), (date '2027-04-04')) v(x), generate_series(-10, 11) o loop
    lo := extract(epoch from g::timestamp)::bigint;
    if not exists (select 1 from pg_inherits i join pg_class c on c.oid = i.inhrelid where i.inhparent = 'public.readings'::regclass
                    and lo between substring(pg_get_expr(c.relpartbound, c.oid) from 'FROM \(''(\d+)')::bigint and substring(pg_get_expr(c.relpartbound, c.oid) from 'TO \(''(\d+)')::bigint - 1) then
      execute format('create table public.%I partition of public.readings for values from (%s) to (%s)', 'readings_s' || to_char(g, 'YYYYMMDD'), lo, lo + 86400);
    end if;
  end loop;
end $$;

-- a plant with k inverters; no answer yet (its login's own builds are at the real clock)
create function pg_temp.mk(v text, k int, zn text default null) returns bigint language plpgsql as $$
declare p bigint := pg_temp.plant('same' || v, 'S' || v);
begin
  perform pg_temp.inv(p, v || '-' || g) from generate_series(1, k) g;
  insert into private.meta (sn, plant_id, ord, used_strings) select v || '-' || g, p, g, '{}' from generate_series(1, k) g on conflict (sn) do nothing;
  if zn is not null then update plants.plants set time_zone = zn where id = p; end if;
  perform pg_temp.cfg(p, 'tariff_import = 3.2, battery_kwh = 12, battery_reserve_pct = 20');
  delete from plants.now where plant = p;
  return p;
end $$;
-- a setting, without its trigger's build at the real clock
create function pg_temp.cfg(p bigint, what text) returns void language plpgsql as $$
begin
  set local session_replication_role = replica;
  execute format('update public.plant_config set %s where plant_id = %s', what, p);
  set local session_replication_role = origin;
end $$;
-- 0..999, the same every time
create function pg_temp.h(p bigint, m bigint, s int) returns int language sql immutable as $$
  select (((hashint8(p * 31 + m / 60) # hashint4(s * 7919)) & 2147483647) % 1000) $$;
-- minutes [a, b): keep of 1000 are there, refill of 1000 of those are the brand's with no reading;
-- a reading of one inverter is missing in lost of 1000
create function pg_temp.fill(p bigint, v text, k int, a bigint, b bigint, keep int default 990, refill int default 50, lost int default 10, s int default 1)
returns void language plpgsql as $$
begin
  set local session_replication_role = replica;
  insert into public.agg_minute (plant_id, ts, pv_w, load_w, batt_w, grid_w, soc, source)
  select p, m, w.pv, w.load, w.batt, w.load + w.batt - w.pv, 20 + pg_temp.h(p, m / 3600, s) % 70,
         case when pg_temp.h(p, m, s + 2) < refill then case when m % 120 = 0 then 'plantfeed' else 'invhistory' end else 'poller' end
    from generate_series(a, b - 60, 60) m
    cross join lateral (select greatest(0, 5000 * sin(pi() * ((m + 7200) % 86400 - 21600) / 43200.0))::int as pv,
                               300 + pg_temp.h(p, m, s + 3) as load, (pg_temp.h(p, m / 600, s + 4) - 500) * 3 as batt) w
   where pg_temp.h(p, m, s) < keep
  on conflict (plant_id, ts) do nothing;
  insert into public.readings (plant_id, sn, ts, device_time, status, grid_volt_v, pv_w, load_w, grid_w, batt_w, batt_soc, carried)
  select p, v || '-' || g, a2.ts,
         to_char(to_timestamp(case when g = 1 then a2.ts else a2.ts - a2.ts % 300 end) at time zone plants.tz(p), 'YYYY-MM-DD HH24:MI:SS'),
         1, case when pg_temp.h(p, a2.ts / 3600, s + 6) < 60 then 0 else 231 end,
         a2.pv_w / k::float8, a2.load_w / k::float8, a2.grid_w / k::float8, a2.batt_w / k::float8, a2.soc, g > 1 and a2.ts % 300 <> 0
    from public.agg_minute a2, generate_series(1, k) g
   where a2.plant_id = p and a2.ts >= a and a2.ts < b and pg_temp.h(p, a2.ts, s + 10 + g) >= lost
         -- a refilled minute: at times one inverter was read in it
     and (a2.source = 'poller' or (g = 1 and pg_temp.h(p, a2.ts, s + 20) < 400))
  on conflict (sn, ts) do nothing;
  set local session_replication_role = origin;
end $$;
-- the same stretch as the nightly rollup leaves it: five-minute rows only
create function pg_temp.rolled(p bigint, v text, k int, a bigint, b bigint, keep int default 5, exact boolean default true, s int default 1)
returns void language plpgsql as $$
begin
  set local session_replication_role = replica;
  insert into public.agg_5m (plant_id, ts, n, n_poller, n_refill, refill_read, pv_w_avg, load_w_avg, batt_w_avg, grid_w_avg, soc_avg, grid_in_w_avg, grid_out_w_avg)
  select p, t, least(5, keep), least(4, keep), case when exact then 1 end, case when t % 900 = 0 then jsonb_build_object(v || '-1', 1) else '{}' end,
         1000.5 + pg_temp.h(p, t, s), 700.25, 100, 200.6, 60, 200.6 + pg_temp.h(p, t, s + 1) / 7.0, 3
    from generate_series(a, b - 300, 300) t on conflict do nothing;
  insert into public.readings_5m (plant_id, sn, ts, n, n_fresh, n_carried, status_last)
  select p, v || '-' || g, t, least(4, keep) - case when g > 1 and t % 1200 = 0 then 1 else 0 end, 4, 0, 1
    from generate_series(a, b - 300, 300) t, generate_series(1, k) g on conflict do nothing;
  set local session_replication_role = origin;
end $$;
-- the brand's own rows: days [f, g], months
create function pg_temp.brand(p bigint, f date, g date, s int default 1, synced timestamptz default null) returns void language plpgsql as $$
begin
  set local session_replication_role = replica;
  insert into public.plant_energy (plant_id, bucket, period, pv_kwh, load_kwh, imp_kwh, exp_kwh, chg_kwh, dischg_kwh, synced_at)
  select p, 'day', x::date, 10 + pg_temp.h(p, extract(epoch from x)::bigint, s) / 37.0, 9 + pg_temp.h(p, extract(epoch from x)::bigint, s + 1) / 41.0,
         pg_temp.h(p, extract(epoch from x)::bigint, s + 2) / 300.0, 0.3, 4.4, 4.1, coalesce(synced, x + interval '30 hours')
    from generate_series(f, g, interval '1 day') x
  on conflict (plant_id, bucket, period) do update set pv_kwh = excluded.pv_kwh, load_kwh = excluded.load_kwh, imp_kwh = excluded.imp_kwh, synced_at = excluded.synced_at;
  set local session_replication_role = origin;
end $$;
create function pg_temp.month(p bigint, f date, pv float8, synced timestamptz default now()) returns void language plpgsql as $$
begin
  set local session_replication_role = replica;
  insert into public.plant_energy (plant_id, bucket, period, pv_kwh, load_kwh, imp_kwh, exp_kwh, chg_kwh, dischg_kwh, synced_at)
  values (p, 'month', f, pv, pv * 0.8, pv * 0.11, null, 60.5, 55.25, synced)
  on conflict (plant_id, bucket, period) do update set pv_kwh = excluded.pv_kwh, load_kwh = excluded.load_kwh, synced_at = excluded.synced_at;
  set local session_replication_role = origin;
end $$;
-- what a plant's answer and kept parts are now, without what is a real clock's or a build's stamp
create function pg_temp.log(what text, p bigint) returns void language plpgsql as $$
declare o plants.now; rev text; d date;
begin
  select * into o from plants.now where plant = p;
  select r.rev into rev from t_rev r where r.plant = p;
  insert into t_rev values (p, o.answer->>'dayRev') on conflict (plant) do update set rev = excluded.rev;
  insert into t_out (label, j) values (what || ' ' || coalesce(to_char(to_timestamp((o.answer->>'at')::bigint) at time zone plants.tz(p), 'MM-DD"T"HH24:MI:SS'), '-'),
    jsonb_build_object('answer', o.answer - 'dayRev', 'newRev', rev is distinct from o.answer->>'dayRev', 'due', o.due_at, 'built', o.built_at,
      'first', o.first_read, 'g', jsonb_build_array(o.grid_on_at, o.grid_on_from, o.grid_off_n, o.grid_seen_ts), 'trends_at', o.trends_at,
      'sums', (select jsonb_object_agg(s.key, coalesce(nullif(s.value, 'null'), '0')) from jsonb_each(o.sums - 'sign') s),
      'flows', case when o.answer->'today' <> 'null' then coalesce(nullif(o.flows->'f', '[]'), '[0, 0, 0, 0, 0, 0, 0]') end, 'tr', o.base->'tr',
      'since', o.base->'since', 'mrow', o.base->'mrow',
      'rows', (select jsonb_agg(to_jsonb(e) - 'built_at' - 'sign_at' - 'src_synced' - 'src_refill' || jsonb_build_object('sign', e.sign_at is not null, 'refill', e.src_refill is not null) order by e.day)
                 from plants.day_energy e where e.plant_id = p)));
end $$;
-- a build at that moment: by the job, or by a save
create function pg_temp.job(what text, p bigint, t bigint, full_ boolean default false) returns void language plpgsql as $$
begin perform plants.now_save(p, to_timestamp(t), full_); perform pg_temp.log(what, p); end $$;
create function pg_temp.save(what text, p bigint, t bigint) returns void language plpgsql as $$
begin perform plants.now_save(p, to_timestamp(t), false, false); perform pg_temp.log(what, p); end $$;
-- the day job: the plant's rows look 3 hours older, so a row built again has another stamp here
-- (one transaction has one clock)
create function pg_temp.days_job(p bigint) returns void language sql as $$
  update plants.day_energy set built_at = built_at - interval '3 hours' where plant_id = p;
  select plants.day_energy_run(100000) $$;
-- a plant done with: the day job has nothing more to do for it
create function pg_temp.done(p bigint) returns void language sql as $$
  delete from public.agg_minute where plant_id = p; delete from public.agg_5m where plant_id = p; delete from public.plant_energy where plant_id = p;
  delete from plants.day_energy where plant_id = p $$;
create function pg_temp.reads(what text, p bigint, f date, g date) returns void language sql as $$
  insert into t_out (label, j) select what || ' ' || x::date, jsonb_build_object('ready', public.day_rows_ready(p, x::date),
      'sum', (select to_jsonb(s) - 'data' from plants.period_figures(p, f, x::date) s), 'email', public.period_figures(p, f, x::date),
      'row', to_jsonb(r) - 'built_at' - 'sign_at' - 'src_synced' - 'src_refill', 'flows', to_jsonb(coalesce(plants.day_flows_raw(p, x::date), '{0,0,0,0,0,0,0}')))
    from generate_series(f, g, interval '1 day') x cross join lateral plants.day_figures(p, x::date) r;
  insert into t_out (label, j) select what || ' slice ' || x::date || '/' || len, jsonb_build_object(
      'energy', (select to_jsonb(e) from plants.slice_energy(p, lo, lo + len) e),
      'coverage', (select jsonb_object_agg(c.sn, c.n) from plants.slice_coverage(p, lo, lo + len) c))
    from generate_series(f, g, interval '1 day') x, (values (59), (301), (21637), (86399)) l(len),
         lateral (select public.day_start_epoch_tz(x::date, plants.tz(p)) as lo) z $$;

-- CASES
-- a day with its matching days before, in part, under 90%, refilled, rolled up; 1, 2, 3 inverters
do $$
declare k int; w text; p bigint; v text; d0 bigint := (select tz.d0 from tz); d date := public.today_tz((select z from tz));
        x date; lo bigint;
begin
  for k in 1 .. 3 loop
    foreach w in array array['full', 'part', 'under', 'refill', 'old'] loop
      v := 'COV' || k || w; p := pg_temp.mk(v, k);
      -- yesterday, a week back; a month and a year back rolled up
      perform pg_temp.fill(p, v, k, d0 - 86400, d0, case w when 'part' then 930 when 'under' then 870 else 995 end,
                           case w when 'refill' then 300 else 40 end, case w when 'under' then 60 else 5 end);
      perform pg_temp.fill(p, v, k, d0 - 7 * 86400, d0 - 6 * 86400, case w when 'under' then 880 else 985 end, 100, 5, 2);
      foreach x in array array[(d - interval '1 month')::date, (d - interval '1 year')::date] loop
        lo := public.day_start_epoch_tz(x, (select z from tz));
        perform pg_temp.rolled(p, v, k, lo, lo + 86400, case w when 'under' then 3 else 5 end, w <> 'old');
        -- some of the day as minutes too (a five-minute slot in both)
        if w = 'part' then
          perform pg_temp.fill(p, v, k, lo + 28800, lo + 30000, 600, 300, 5, 3);
          update public.agg_5m set pv_w_avg = null where plant_id = p and ts = lo + 29100;
        end if;
      end loop;
      -- two years of days for one: the year's trend needs every day of the year before
      perform pg_temp.brand(p, d - case when k = 2 and w = 'part' then 720 else 70 end, d - 1);
      perform pg_temp.brand(p, (d - interval '13 months')::date, (d - interval '11 months')::date);
      perform pg_temp.days_job(p);
      if k = 1 and w = 'full' then analyze public.agg_minute; analyze public.readings; analyze plants.day_energy; analyze public.plant_energy; end if;
      perform pg_temp.fill(p, v, k, d0, d0 + 43200, 990, 30);
      perform pg_temp.save('cover', p, d0 + 3600); perform pg_temp.job('cover', p, d0 + 3700);
      perform pg_temp.job('cover', p, d0 + 43190); perform pg_temp.save('cover', p, d0 + 43210); perform pg_temp.job('cover', p, d0 + 43260);
      if k = 2 then perform pg_temp.reads('read', p, d - 8, d - 1); end if;
      if w = 'part' then perform pg_temp.reads('read', p, (d - interval '1 month')::date, (d - interval '1 month')::date); end if;
      perform pg_temp.done(p);
    end loop;
  end loop;
end $$;

-- the day, week, month and year turn: minute by minute across midnight, saves and the job
do $$
declare k int; p bigint; v text; n date; lo bigint; t bigint; d date := public.today_tz((select z from tz)); turns date[]; i int := 0;
        zn text := (select z from tz);
begin
  turns := array[d, (date_trunc('week', d) + interval '7 days')::date, (date_trunc('month', d) + interval '1 month')::date, (date_trunc('year', d) + interval '1 year')::date,
                 (date_trunc('month', d) + interval '3 months')::date - 1 /* the day before a month's first: 31 of a month, no such day before */];
  foreach n in array turns loop
    i := i + 1; k := 1 + i % 3; v := 'TURN' || i; p := pg_temp.mk(v, k); lo := public.day_start_epoch_tz(n, zn);
    perform pg_temp.brand(p, n - 45, n - 2); perform pg_temp.brand(p, (n - interval '1 year')::date - 3, (n - interval '1 year')::date + 1);
    perform pg_temp.month(p, (date_trunc('month', n) - interval '5 months')::date, 310.5);
    perform pg_temp.days_job(p);
    insert into plants.day_energy select r.* from generate_series(n - 45, n - 2, interval '1 day') x cross join lateral plants.day_figures(p, x::date) r on conflict do nothing;
    perform pg_temp.fill(p, v, k, lo - 8 * 86400, lo - 6 * 86400, 990, 20); perform pg_temp.fill(p, v, k, lo - 86400, lo - 120, 995, 30);
    for t in select generate_series(lo - 600, lo + 1500, 60) loop
      -- the last minutes of the day land late, the new day's as they come
      if t = lo + 120 then perform pg_temp.fill(p, v, k, lo - 120, lo, 1000, 0); end if;
      if t >= lo + 60 then perform pg_temp.fill(p, v, k, t - 60, t, 1000, 100); end if;
      if pg_temp.h(p, t, 5) < 700 then perform pg_temp.save('turn' || i, p, t + 7); end if;
      perform pg_temp.job('turn' || i, p, t + 2 + p % 40);
      -- the day job comes round after midnight
      if t = lo + 900 then
        update plants.day_energy set built_at = day_energy.built_at - interval '1 minute', pv = r.pv, load = r.load, imp = r.imp
          from (select (plants.day_figures(p, n - 1)).*) r where day_energy.plant_id = p and day_energy.day = n - 1;
      end if;
    end loop;
    perform pg_temp.done(p);
  end loop;
end $$;

-- a clock change: a day of 23 and of 25 hours, and the days after that match them
do $$
declare w record; p bigint; v text; lo bigint; i int := 0; g date;
begin
  for w in select * from (values ('America/New_York', date '2026-11-01'), ('Europe/London', date '2026-10-25'), ('America/New_York', date '2027-03-14'),
                                 ('Europe/London', date '2027-03-28'), ('Australia/Lord_Howe', date '2027-04-04')) x(zn, day) loop
    i := i + 1; v := 'DST' || i; p := pg_temp.mk(v, 2, w.zn);
    perform pg_temp.brand(p, w.day - 40, w.day + 8);
    for g in select generate_series(w.day - 1, w.day + 8, interval '1 day')::date loop
      lo := public.day_start_epoch_tz(g, w.zn);
      perform pg_temp.fill(p, v, 2, lo, public.day_start_epoch_tz(g + 1, w.zn), 990, 60);
      insert into plants.day_energy select r.* from generate_series(g - 35, g - 1, interval '1 day') x cross join lateral plants.day_figures(p, x::date) r on conflict do nothing;
      perform pg_temp.job('clock', p, lo + 30); perform pg_temp.save('clock', p, lo + 5000); perform pg_temp.job('clock', p, lo + 6000);
      perform pg_temp.job('clock', p, lo + 50000); perform pg_temp.job('clock', p, public.day_start_epoch_tz(g + 1, w.zn) - 20);
    end loop;
    perform pg_temp.reads('clock read', p, w.day - 1, w.day + 1); perform pg_temp.done(p);
  end loop;
end $$;

-- a refill of today, as it is banked and as its step ends; a late upload; a minute replaced
do $$
declare w text; r text; p bigint; v text; n int := 0; did bigint; c uuid; zn text := (select z from tz);
        d date := public.today_tz((select z from tz)) + 5; d0 bigint := public.day_start_epoch_tz(public.today_tz((select z from tz)) + 5, (select z from tz)); t bigint := public.day_start_epoch_tz(public.today_tz((select z from tz)) + 5, (select z from tz)) + 43200;
begin
  foreach w in array array['check:ok', 'import:ok', 'check:throttled', 'gap:ok', 'gap:failed', 'gap:wait'] loop
    n := n + 1; r := split_part(w, ':', 2); w := split_part(w, ':', 1); v := 'RF' || n; p := pg_temp.mk(v, 1 + n % 3);
    perform pg_temp.brand(p, d - 35, d - 1);
    perform pg_temp.fill(p, v, 1 + n % 3, d0 - 86400, d0); perform pg_temp.fill(p, v, 1 + n % 3, d0, d0 + 7 * 3600); perform pg_temp.fill(p, v, 1 + n % 3, d0 + 9 * 3600, t);
    insert into public.agg_minute (plant_id, ts, pv_w, load_w, batt_w, grid_w, soc, source) values (p, d0 + 7 * 3600, 0, 0, 0, 0, 50, 'poller_partial') on conflict do nothing;
    insert into private.gaps (plant_id, from_ts, to_ts) values (p, d0 + 7 * 3600, d0 + 9 * 3600);
    perform pg_temp.job('refill', p, t);
    c := gen_random_uuid();
    insert into history.days (plant, day, kind, why, due_at, claim, claimed_until, version, lane)
    values (p, d, 'minutes', w, to_timestamp(t), c, to_timestamp(t + 900), (select i.version from plants.plant_info i where i.id = p),
            (select rr.lane from billing.reading_routes(now()) rr where rr.plant = p limit 1)) returning id into did;
    perform pg_temp.save('refill', p, t + 15);
    perform history.bank_minutes(did, c, (select jsonb_agg(jsonb_build_object('ts', m, 'pv_w', 6000, 'load_w', 3000, 'grid_w', 1000, 'batt_w', -200))
      from generate_series(d0 + 7 * 3600, d0 + 8 * 3600 + 1740, 60) m), 'invhistory', to_timestamp(t + 30));
    perform pg_temp.log('refill', p);
    -- only minutes after the kept sums: no build of its own
    perform history.bank_minutes(did, c, jsonb_build_array(jsonb_build_object('ts', t - 180, 'pv_w', 100, 'load_w', 3000, 'grid_w', 1000, 'batt_w', -200)), 'plantfeed', to_timestamp(t + 40));
    perform pg_temp.log('refill', p);
    -- yesterday's and today's in one go; then yesterday's only
    perform history.bank_minutes(did, c, (select jsonb_agg(jsonb_build_object('ts', m, 'pv_w', 600, 'load_w', 300, 'grid_w', 10, 'batt_w', 0)) from generate_series(d0 - 1200, d0 + 1200, 60) m), 'plantfeed', to_timestamp(t + 50));
    perform pg_temp.log('refill', p);
    perform history.bank_minutes(did, c, (select jsonb_agg(jsonb_build_object('ts', m, 'pv_w', 600, 'load_w', 300, 'grid_w', 10, 'batt_w', 0)) from generate_series(d0 - 40000, d0 - 36000, 60) m), 'plantfeed', to_timestamp(t + 55));
    perform pg_temp.log('refill', p);
    perform history.step_done('day', did, c, r, null, to_timestamp(t + 60));
    perform pg_temp.log('refill', p);
    perform pg_temp.save('refill', p, t + 75); perform pg_temp.job('refill', p, t + 400);
    -- a late upload: 8 minutes late (still summed), 25 minutes late (not, until a full build)
    perform pg_temp.fill(p, v, 1 + n % 3, t, t + 300); perform pg_temp.save('late', p, t + 780);
    perform pg_temp.fill(p, v, 1 + n % 3, t + 300, t + 360); perform pg_temp.save('late', p, t + 1500);
    perform pg_temp.fill(p, v, 1 + n % 3, t + 360, t + 420); perform pg_temp.save('late', p, t + 2200); perform pg_temp.job('late', p, t + 2300);
    perform pg_temp.job('late', p, t + 2400, true);
    -- a build from before the last one: made at the last one's moment
    perform pg_temp.save('late', p, t + 2100); perform pg_temp.done(p);
  end loop;
end $$;

-- a refill of a past day, an import, a brand day and month corrected, rows built again by the day job
do $$
declare k int; p bigint; v text; d date := public.today_tz((select z from tz)); d0 bigint := (select tz.d0 from tz); t bigint := pg_temp.noon();
begin
  for k in 1 .. 3 loop
    v := 'PAST' || k; p := pg_temp.mk(v, k);
    perform pg_temp.fill(p, v, k, d0 - 5 * 86400, d0 - 4 * 86400 + 3600); perform pg_temp.fill(p, v, k, d0 - 2 * 86400, t, 800);
    perform pg_temp.brand(p, d - 40, d - 3); perform pg_temp.month(p, (date_trunc('month', d) - interval '4 months')::date, 222.2);
    perform pg_temp.days_job(p); perform pg_temp.job('past', p, t);
    -- its missing minutes come: the day's refill closes
    set local session_replication_role = replica;
    insert into public.agg_minute (plant_id, ts, pv_w, load_w, batt_w, grid_w, source) select p, m, 900, 400, 100, -400, 'plantfeed'
      from generate_series(d0 - 2 * 86400, d0 - 60, 60) m on conflict do nothing;
    set local session_replication_role = origin;
    insert into history.days (plant, day, kind, why, due_at, status, closed_at) values (p, d - 1, 'minutes', 'gap', now(), 'done', now()), (p, d - 2, 'minutes', 'check', now(), 'given_up', now());
    perform pg_temp.days_job(p); perform pg_temp.job('past', p, t + 60); perform pg_temp.reads('past read', p, d - 6, d - 1);
    -- an import: earlier days and their brand rows
    perform pg_temp.brand(p, d - 100, d - 41); perform pg_temp.month(p, (date_trunc('month', d) - interval '7 months')::date, 555.5);
    perform pg_temp.rolled(p, v, k, d0 - 50 * 86400, d0 - 48 * 86400);
    perform pg_temp.days_job(p); perform pg_temp.save('import', p, t + 120); perform pg_temp.job('import', p, t + 400);
    -- corrections: a day row with another figure, one synced again unchanged, a day that becomes the brand's finished one, a month
    perform pg_temp.brand(p, d - 12, d - 12, 9, now() + interval '1 second'); perform pg_temp.brand(p, d - 13, d - 13, 1, now() + interval '1 second');
    perform pg_temp.brand(p, d - 1, d - 1, 1, now() + interval '2 days');
    perform pg_temp.month(p, (date_trunc('month', d) - interval '7 months')::date, 444.4, now() + interval '1 hour');
    insert into t_out (label, j) values ('ready ' || k, jsonb_build_object('r', public.day_rows_ready(p, d - 1), 's', public.day_rows_ready(p, d - 2), 't', public.day_rows_ready(p, d - 300)));
    -- a row built 5 minutes after its day ended, and 20
    update plants.day_energy set built_at = to_timestamp(d0 - 86400 + 300) where plant_id = p and day = d - 2;
    insert into t_out (label, j) values ('ready early ' || k, jsonb_build_object('r', public.day_rows_ready(p, d - 2), 'row', (select to_jsonb(e) - 'sign_at' - 'src_refill' from plants.day_energy e where e.plant_id = p and e.day = d - 2)));
    update plants.day_energy set built_at = to_timestamp(d0 - 86400 + 1200) where plant_id = p and day = d - 2;
    insert into t_out (label, j) values ('ready late ' || k, jsonb_build_object('r', public.day_rows_ready(p, d - 2)));
    perform pg_temp.days_job(p); perform pg_temp.save('correct', p, t + 420); perform pg_temp.job('correct', p, t + 800); perform pg_temp.reads('correct read', p, d - 14, d - 1);
    -- a month with no row, then one with a null figure
    perform pg_temp.month(p, (date_trunc('month', d) - interval '9 months')::date, null, now() + interval '2 hours'); perform pg_temp.job('correct', p, t + 900);
    -- a battery or grid setting, the rate
    perform pg_temp.cfg(p, 'has_battery = false'); perform pg_temp.days_job(p); perform pg_temp.job('setting', p, t + 960);
    perform pg_temp.cfg(p, 'has_battery = true, has_grid = false, features_source = ''user'''); perform pg_temp.job('setting', p, t + 1020); perform pg_temp.days_job(p); perform pg_temp.job('setting', p, t + 1080);
    perform pg_temp.cfg(p, 'tariff_import = 0'); perform pg_temp.job('setting', p, t + 1400); perform pg_temp.done(p);
  end loop;
end $$;

-- the battery's sign decided: the stored watts turn round, today and the past days
do $$
declare p bigint; v text; k int; d0 bigint := (select tz.d0 from tz); t bigint := pg_temp.noon(); i int; r jsonb; d date := public.today_tz((select z from tz));
begin
  for k in 1 .. 2 loop
    v := 'SIGN' || k; p := pg_temp.mk(v, k);
    perform pg_temp.fill(p, v, k, d0 - 2 * 86400, d0 + 9 * 3600);
    perform pg_temp.days_job(p); perform pg_temp.job('sign', p, t);
    set local session_replication_role = replica;
    for i in 0 .. 89 loop
      insert into public.readings (plant_id, sn, ts, status, batt_soc, batt_power_w, batt_w, carried) values (p, v || '-9', extract(epoch from now())::bigint / 60 * 60 - 7200 + i * 60, 1, 20 + i / 5, -2000, 2000, false) on conflict do nothing;
    end loop;
    set local session_replication_role = origin;
    r := public.batt_sign_detect(p, 'charging');
    delete from plants.now where plant = p and built_at > to_timestamp(t);
    perform pg_temp.save('sign', p, t + 60); perform pg_temp.days_job(p); perform pg_temp.job('sign', p, t + 120); perform pg_temp.save('sign', p, t + 180); perform pg_temp.job('sign', p, t + 500); perform pg_temp.done(p);
  end loop;
end $$;

-- no readings, paused, resumed, deleted, linked again; a fresh link with only the brand's month row
do $$
declare p bigint; q bigint; r bigint; v text; d date := public.today_tz((select z from tz)); d0 bigint := (select tz.d0 from tz); t bigint := pg_temp.noon();
begin
  p := pg_temp.mk('NONE', 2);
  perform pg_temp.job('none', p, t - 3600); perform pg_temp.save('none', p, t - 60); perform pg_temp.job('none', p, d0 + 86400 + 10);
  -- paused with readings, across a midnight, and resumed
  q := pg_temp.mk('PAUSE', 2); perform pg_temp.brand(q, d - 40, d - 2);
  perform pg_temp.fill(q, 'PAUSE', 2, d0 - 86400, d0 + 30000); perform pg_temp.days_job(q); perform pg_temp.job('pause', q, t - 12000);
  update billing.seats set closed_at = to_timestamp(t - 11000), close_reason = 'support' where plant = q;
  delete from plants.now where plant = q and built_at > to_timestamp(t); perform pg_temp.job('pause', q, t - 10900); perform pg_temp.job('pause', q, t); perform pg_temp.job('pause', q, d0 + 86400 + 5);
  perform pg_temp.job('pause', q, d0 + 86400 + 400);
  update billing.seats set closed_at = null, close_reason = null where plant = q; delete from plants.now where plant = q and built_at > to_timestamp(d0 + 86400 + 400);
  perform pg_temp.fill(q, 'PAUSE', 2, d0 + 86400 + 400, d0 + 86400 + 4000); perform pg_temp.save('pause', q, d0 + 86400 + 4000); perform pg_temp.job('pause', q, d0 + 86400 + 4100); perform pg_temp.done(q);
  -- listed for deleting: no row of yesterday at the turn; deleted; linked again with an import
  r := pg_temp.mk('DEL', 3); perform pg_temp.brand(r, d - 40, d - 2); perform pg_temp.month(r, (date_trunc('month', d) - interval '3 months')::date, 333);
  perform pg_temp.fill(r, 'DEL', 3, d0 - 2 * 86400, d0 + 86400); perform pg_temp.days_job(r); perform pg_temp.job('delete', r, d0 + 80000);
  insert into private.history_delete_queue (plant_id) values (r);
  delete from plants.day_energy where plant_id = r and day >= d - 1; perform pg_temp.job('delete', r, d0 + 86400 + 20); perform pg_temp.days_job(r);
  insert into t_out (label, j) values ('ready delete', jsonb_build_object('a', public.day_rows_ready(r, d - 1), 'b', public.day_rows_ready(r, d - 5), 'c', public.day_rows_ready(r, d), 'd', public.day_rows_ready(1, d)));
  -- what the background run deletes (it commits, so not it)
  delete from public.readings where plant_id = r; delete from public.strings where plant_id = r; delete from public.readings_5m where plant_id = r; delete from public.strings_5m where plant_id = r; delete from public.agg_minute where plant_id = r; delete from public.agg_5m where plant_id = r; delete from public.plant_energy where plant_id = r; delete from plants.day_energy where plant_id = r; delete from public.inverter_history where plant_id = r; delete from public.inverter_history_5m where plant_id = r; delete from public.grid_off where plant_id = r; delete from private.gaps where plant_id = r; delete from private.grid_off_progress where plant_id = r;
  perform pg_temp.save('delete', r, d0 + 86400 + 80); perform pg_temp.job('delete', r, d0 + 86400 + 400);
  delete from private.history_delete_queue where plant_id = r;
  perform pg_temp.job('relink', r, d0 + 86400 + 460); perform pg_temp.month(r, date_trunc('month', d + 1)::date, 88.8); perform pg_temp.job('relink', r, d0 + 86400 + 500);
  perform pg_temp.brand(r, d - 30, d - 1); perform pg_temp.fill(r, 'DEL', 3, d0 + 86400 + 500, d0 + 86400 + 3000); perform pg_temp.save('relink', r, d0 + 86400 + 3010);
  perform pg_temp.days_job(r); perform pg_temp.job('relink', r, d0 + 86400 + 3100); perform pg_temp.done(r);
  -- a fresh link: the brand's month row, then today over it
  p := pg_temp.mk('FRESH', 1); perform pg_temp.month(p, date_trunc('month', d)::date, 3.3); perform pg_temp.job('fresh', p, t);
  perform pg_temp.fill(p, 'FRESH', 1, d0, t); perform pg_temp.save('fresh', p, t + 30); perform pg_temp.job('fresh', p, t + 400, true);
end $$;

-- 24 plants, each with days, gaps, refills and builds in an order of its own (the same both times)
do $$
declare i int; j int; k int; p bigint; v text; d date := public.today_tz((select z from tz)); d0 bigint := (select tz.d0 from tz) ; t bigint; x int; b bigint;
begin
  for i in 1 .. 24 loop
    k := 1 + i % 3; v := 'RND' || i; p := pg_temp.mk(v, k);
    perform pg_temp.brand(p, d - 10 - 9 * i, d - 2 - i % 3, i);
    for j in 0 .. i % 5 loop perform pg_temp.month(p, (date_trunc('month', d) - make_interval(months => 1 + j * (1 + i % 3)))::date, 100 + 31.3 * j); end loop;
    perform pg_temp.fill(p, v, k, d0 - 7 * 86400, d0 - 6 * 86400, 850 + pg_temp.h(i, 60, 1) % 150, pg_temp.h(i, 120, 2) % 200, 20, i);
    perform pg_temp.fill(p, v, k, d0 - 86400, d0, 850 + pg_temp.h(i, 180, 3) % 150, pg_temp.h(i, 240, 4) % 200, 20, i);
    perform pg_temp.days_job(p);
    t := d0 + 60 * (pg_temp.h(i, 300, 5));
    perform pg_temp.fill(p, v, k, d0, t, 950, 60, 10, i);
    for j in 1 .. 14 loop
      x := pg_temp.h(i, j * 60, 6); b := t;
      t := t + case x % 4 when 0 then 60 when 1 then 300 when 2 then 1860 else 14400 + x * 10 end;
      perform pg_temp.fill(p, v, k, b, t - (x % 3) * 60, 960, 80, 10, i + j);
      case x % 7
        when 0 then perform pg_temp.job('random', p, t, true);
        when 1 then perform pg_temp.cfg(p, 'tariff_import = ' || x % 5); perform pg_temp.job('random', p, t);
        when 2 then perform pg_temp.days_job(p); perform pg_temp.save('random', p, t);
        when 3 then perform pg_temp.brand(p, d - 3, d - 1, x, now() + make_interval(hours => 48 + j)); perform pg_temp.days_job(p); perform pg_temp.job('random', p, t);
        when 4 then perform pg_temp.month(p, (date_trunc('month', d) - interval '2 months')::date, x, now() + make_interval(hours => j)); perform pg_temp.save('random', p, t);
        when 5 then perform pg_temp.save('random', p, t - 240);
        else perform pg_temp.job('random', p, t); end case;
    end loop;
    perform pg_temp.done(p);
  end loop;
end $$;

-- CASES END
select setval('plants.plant_id_seq', 1747000500000, false);
-- saved by one, built on by the other: what was kept is read the same (figures-same.mjs puts the
-- new functions in at the line below, in its third run)
create temp table t_sw as select i, pg_temp.mk('SW' || i, 1 + i % 3) as p from generate_series(1, 6) i;
select pg_temp.brand(p, public.today_tz('Africa/Johannesburg') - 45, public.today_tz('Africa/Johannesburg') - 2), pg_temp.month(p, (date_trunc('month', now()) - interval '4 months')::date, 99.9),
       pg_temp.fill(p, 'SW' || i, 1 + i % 3, d0 - 86400 * 2, d0 + 30000 + 1800 * i), pg_temp.days_job(p), pg_temp.job('switch', p, d0 + 30000 + 1800 * i) from t_sw, tz \g /dev/null
-- SWITCH
select pg_temp.fill(p, 'SW' || i, 1 + i % 3, d0 + 30000 + 1800 * i, d0 + 31000 + 1800 * i), pg_temp.save('switch', p, d0 + 30060 + 1800 * i), pg_temp.save('switch', p, d0 + 30900 + 1800 * i),
       pg_temp.job('switch', p, d0 + 31000 + 1800 * i), pg_temp.save('switch', p, d0 + 86400 + 40), pg_temp.job('switch', p, d0 + 86400 + 400) from t_sw, tz \g /dev/null
select setval('plants.plant_id_seq', s.last_value, s.is_called) from seq_was s;
select label || E'\t' || j::text from t_out order by n;
