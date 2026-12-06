-- SOLAR-813 (2): history.check_queue on a production-sized copy (47 plants, 61 inverters, 31 days of
-- minutes). LOCAL database only, at the newest migration; one transaction, rolled back. Run by
-- npm run test:timing (scripts/history-check-timing.mjs).
-- Exit 0 when every check holds; raises (psql exits 3) when one fails.
begin;
set client_min_messages = warning;
\timing off

create temp table tz as select 'Africa/Johannesburg'::text as z,
  public.day_start_epoch_tz(public.today_tz('Africa/Johannesburg'), 'Africa/Johannesburg') as d0;

-- an owner on a paid Home plan with one plant chosen and read (as plant-state-journey-tests)
create function pg_temp.plant(p_vendor text) returns bigint language plpgsql as $$
declare u uuid := gen_random_uuid(); at timestamptz := now() - interval '1 day'; a uuid; l uuid := gen_random_uuid();
        p bigint := plants.plant_for('sunsynk', p_vendor); pr billing.prices;
begin
  insert into auth.users (id, email) values (u, 'timing' || p_vendor || '@state.test');
  insert into public.plant_config (plant_id) values (p) on conflict (plant_id) do nothing;
  insert into billing.accounts (user_id, market, created_at) values (u, 'ZA', at) returning id into a;
  perform plants.link_login(a, 'sunsynk', 'timing' || p_vendor,
    jsonb_build_array(jsonb_build_object('id', p_vendor, 'name', 'Timing')), at, 'owner', l);
  update plants.logins set last_try = 'ok', last_try_at = now(), last_ok_at = now() where id = l;
  perform billing.set_chosen_plants(a, array[p], at);
  select * into pr from billing.prices where plan = 'home' and market = 'ZA' and interval = 'month' and offer is null and active_until is null;
  insert into billing.subscriptions (account, price, plan, currency, interval, amount_minor, extra_place_minor,
                                     status, started_at, billing_day, period_start, period_end)
  values (a, pr.id, 'home', 'ZAR', 'month', pr.amount_minor, pr.extra_place_minor, 'active', at,
          extract(day from at at time zone 'Africa/Johannesburg'), at, at + interval '1 month');
  update billing.accounts set trial_ends_at = least(trial_ends_at, at) where id = a and trial_started_at is not null;
  return p;
end $$;

create temp table pl as select pg_temp.plant('9908130' || lpad(g::text, 3, '0')) as p from generate_series(1, 47) g;
-- their imports finished: no day left queued by them (a queued day is not checked again)
update history.days d set status = 'done', closed_at = now() from pl where d.plant = pl.p and d.status = 'queued';
set local session_replication_role = replica;
create temp table iv as select pl.p, pl.p || x.s as sn from pl cross join (values ('a'), ('b')) x(s) where x.s = 'a' or pl.p % 47 < 14;
insert into private.inverters (sn, plant_id) select sn, p from iv;
-- 30 days stored summed before the 14 days of inverter blocks
insert into plants.inverter_5m (plant_id, ts, sn, covered_s, live_s, voted_s, grid_off_s, pv_wh, load_wh)
select pl.p, t, '', 300, 0, 0, 0, 10, 10
  from pl cross join generate_series((select d0 from tz) - 44 * 86400, (select d0 from tz) - 14 * 86400 - 300, 300) t;
insert into plants.inverter_5m (plant_id, ts, sn, covered_s, live_s, voted_s, grid_off_s, pv_wh, load_wh)
select iv.p, t, iv.sn, 300, 300, 0, 0, 10, 10
  from iv
  cross join generate_series((select d0 from tz) - 14 * 86400, extract(epoch from now())::bigint - 300, 300) t;
insert into public.agg_minute (plant_id, ts, pv_w, load_w, batt_w, grid_w, soc, source)
select pl.p, t, 1000, 500, 0, 0, 50, 'poller'
  from pl cross join generate_series((select d0 from tz) - 44 * 86400, extract(epoch from now())::bigint - 60, 60) t
 where t >= (select d0 from tz) - 31 * 86400;
insert into plants.inverter_spans (plant_id, sn, from_ts, last_ts)
select iv.p, iv.sn, (select d0 from tz) - 14 * 86400, (extract(epoch from now())::bigint / 300) * 300
  from iv;
select count(*) as inverters from iv \gset
set local session_replication_role = origin;
analyze plants.inverter_5m; analyze public.agg_minute; analyze plants.inverter_spans;

-- SOLAR-813 (2): six runs cut at 1 s each keep what they checked (production's 8 s limit cancelled a
-- whole pass and every remembered day with it): days remembered grow run on run until none is left;
-- then a run given the time leaves none.
do $$
declare r jsonb; k bigint; k0 bigint := -1;
begin
  for i in 0..5 loop
    r := history.check_queue(now() + make_interval(mins => i), interval '1 s');
    k := (select count(*) from history.minute_days m join pl on pl.p = m.plant_id);
    raise warning 'check_queue cut run %: % days remembered, %', i + 1, k, r;
    if not (k > k0 or (r->>'left')::int = 0) then
      raise exception 'FAIL: cut run % did not go on from the last (% remembered, %)', i + 1, k, r;
    end if;
    k0 := k;
  end loop;
  r := history.check_queue(now() + interval '6 hours', interval '10 minutes');
  raise warning 'check_queue full run: % days remembered, %', (select count(*) from history.minute_days m join pl on pl.p = m.plant_id), r;
  if (r->>'left')::int > 0 then raise exception 'FAIL: % days left after a full run', r->>'left'; end if;
end $$;

-- SOLAR-832: the check's per-day reads are index-only scans on the 0399 indexes (on production the
-- table reads, one page a row, took 1.6 s a day cold; the first-block search walked ~10,000 entries a day)
insert into public.inverter_history (plant_id, sn, ts, pv_w)
select iv.p, iv.sn, t, case when (t / 60) % 5 = 0 then 100 end
  from iv cross join generate_series((select d0 from tz) - 3 * 86400, (select d0 from tz) - 2 * 86400, 60) t
 on conflict do nothing;
analyze public.inverter_history;
create function pg_temp.plan(q text) returns text language plpgsql as $$
declare r record; o text := '';
begin
  for r in execute 'explain ' || q loop o := o || r."QUERY PLAN" || chr(10); end loop;
  return o;
end $$;
-- each index covers its read: with the other indexes on those tables dropped (rolled back with the rest)
-- and seq and bitmap scans off, the plan must be an index-only scan on it. Which plan production picks
-- also depends on how much of a table is all-visible, which a test's transaction can't set.
alter table public.agg_minute drop constraint agg_minute_pkey;
drop index public.agg_minute_ts_idx;
alter table plants.inverter_5m drop constraint inverter_5m_pkey;
alter table public.inverter_history drop constraint inverter_temp_pkey;
drop index public.inverter_history_plant_ts;
set local enable_seqscan = off; set local enable_bitmapscan = off;
create function pg_temp.uses(what text, idx text, q text) returns void language plpgsql as $$
declare x text := pg_temp.plan(q);
begin
  if x not like '%Index Only Scan using ' || idx || ' %' then raise exception 'FAIL: % is not an index-only scan on %: %', what, idx, x; end if;
end $$;
do $$
declare p bigint := (select min(pl.p) from pl); lo bigint := (select d0 from tz) - 3 * 86400; hi bigint := (select d0 from tz) - 2 * 86400;
        sn text := (select min(iv.sn) from iv where iv.p = (select min(pl.p) from pl));
begin
  perform pg_temp.uses('a day''s minutes', 'agg_minute_whole', format('select count(*) from public.agg_minute a where a.plant_id = %s and a.ts >= %s and a.ts < %s and a.source <> ''poller_partial'' and a.ts %% 60 = 0', p, lo, hi));
  perform pg_temp.uses('an inverter''s day of blocks', 'inverter_5m_plant_sn_ts', format('select sum(k.covered_s) from plants.inverter_5m k where k.plant_id = %s and k.sn = %L and k.ts >= %s and k.ts < %s', p, sn, lo, hi));
  perform pg_temp.uses('an inverter''s blocks within 2 days', 'inverter_5m_plant_sn_ts', format('select exists (select 1 from plants.inverter_5m k where k.plant_id = %s and k.sn = %L and k.ts >= %s and k.ts < %s and k.covered_s > 0)', p, sn, lo - 172800, hi + 172800));
  perform pg_temp.uses('the first inverter block', 'inverter_5m_first_block', format('select min(k.ts) from plants.inverter_5m k where k.plant_id = %s and k.sn <> %L and k.covered_s > 0 and k.ts >= %s', p, '', lo - 30 * 86400));
  perform pg_temp.uses('a day''s first sample', 'inverter_history_pv', format('select min(h.ts) from public.inverter_history h where h.plant_id = %s and h.pv_w is not null and h.ts >= %s and h.ts < %s', p, lo, hi));
  perform pg_temp.uses('an inverter''s samples in a day', 'inverter_history_pv', format('select exists (select 1 from public.inverter_history h where h.plant_id = %s and h.sn = %L and h.ts >= %s and h.ts < %s and h.pv_w is not null)', p, sn, lo, hi));
  -- the first-block search as block_gap writes it (plans as chosen, seq and bitmap scans on) (its bound from the spans): one row off the index
  perform set_config('enable_seqscan', 'on', true); perform set_config('enable_bitmapscan', 'on', true);
  if pg_temp.plan(format('select min(k.ts) from plants.inverter_5m k where k.plant_id = %s and k.sn <> %L and k.covered_s > 0 and k.ts >= coalesce((select min(s.from_ts) from plants.inverter_spans s where s.plant_id = %s), 0)', p, '', p))
     not similar to '%Limit%inverter_5m_first_block%' then
    raise exception 'FAIL: the first-block search does not take one row off inverter_5m_first_block';
  end if;
  raise warning 'check_queue reads: index-only on the 0399 indexes';
end $$;

rollback;
