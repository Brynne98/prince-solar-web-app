-- "No readings" after 60 minutes (SOLAR-772): email_sweep, the plant and one inverter. One
-- transaction, rolled back. Local database only, at the newest migration.
--   psql "$DB_URL" -v ON_ERROR_STOP=1 -f scripts/sql/no-readings-tests.sql
-- Exit code decides: any wrong case raises, after every case has run.
\set QUIET on
\o /dev/null
begin;
create temp table checks (n serial);
create temp table fails (what text);
create function pg_temp.eq(label text, got anyelement, want anyelement) returns void language plpgsql as $$
begin
  insert into pg_temp.checks default values;
  if got is distinct from want then insert into pg_temp.fails values (format('%s: got %s, want %s', label, got, want)); end if;
end $$;
-- k minutes back from this minute's start
create function pg_temp.k(m int) returns bigint language sql as $$ select floor(extract(epoch from now()) / 60)::bigint * 60 - m * 60 $$;
create function pg_temp.pid() returns bigint language sql as $$ select plants.plant_for('sunsynk', '9772001') $$;
create function pg_temp.sn(x text) returns text language sql as $$ select '9772' || x $$;

select count(private.ensure_day_partition(t, d::date)) from unnest(array['readings', 'strings']) t,
       generate_series(current_date - 2, current_date, interval '1 day') d \g /dev/null
insert into auth.users (id, email) values ('00000000-0000-0000-0000-000000000772', 'quiet@t.test');
insert into public.plant_config (plant_id) values (pg_temp.pid());
do $$ declare at timestamptz := now() - interval '1 day'; a uuid; l uuid := gen_random_uuid(); pr billing.prices;
begin
  insert into billing.accounts (user_id, market, created_at) values ('00000000-0000-0000-0000-000000000772', 'ZA', at) returning id into a;
  perform plants.link_login(a, 'sunsynk', 'quiet772', jsonb_build_array(jsonb_build_object('id', '9772001', 'name', 'Quiet')), at, 'owner', l);
  perform billing.set_chosen_plants(a, array[pg_temp.pid()], at);
  select * into pr from billing.prices where plan = 'home' and market = 'ZA' and interval = 'month' and offer is null and active_until is null;
  insert into billing.subscriptions (account, price, plan, currency, interval, amount_minor, extra_place_minor, status, started_at, billing_day, period_start, period_end)
  values (a, pr.id, 'home', 'ZAR', 'month', pr.amount_minor, pr.extra_place_minor, 'active', at,
          extract(day from at at time zone 'Africa/Johannesburg'), at, at + interval '1 month');
  update billing.accounts set trial_ends_at = least(trial_ends_at, at) where id = a and trial_started_at is not null;
end $$;
insert into private.inverters (sn, plant_id) select pg_temp.sn(x), pg_temp.pid() from unnest(array['M', 'S']) x;

-- The state before each case: the plant's newest reading, the inverters', the last finished
-- minute, and how the login's last try went (all in minutes back; the pace is 1 minute).
create function pg_temp.st(plant_new int, m_new int, s_new int, stepped int, outcome text default 'ok', tried int default 0) returns void language plpgsql as $$
begin
  update private.plant_alert_state set stale = false, stale_key = null, started_at = null where plant_id <> pg_temp.pid();
  update plants.brand_state set down = false, up_at = null, clear_since = null;
  delete from public.agg_minute where plant_id = pg_temp.pid();
  delete from public.email_queue where plant_id = pg_temp.pid();
  delete from public.readings where plant_id = pg_temp.pid();
  delete from plants.now where plant = pg_temp.pid();
  delete from private.plant_alert_state where plant_id = pg_temp.pid();
  delete from private.inverter_alert_state where plant_id = pg_temp.pid();
  insert into private.plant_alert_state (plant_id, last_dev, new_ts, stepped_ts) values (pg_temp.pid(), pg_temp.k(plant_new) - 10, pg_temp.k(plant_new), pg_temp.k(stepped));
  insert into private.inverter_alert_state (plant_id, sn, last_dev, new_ts, upload_s, gap_s)
  values (pg_temp.pid(), pg_temp.sn('M'), pg_temp.k(m_new) - 10, pg_temp.k(m_new), 60, 60),
         (pg_temp.pid(), pg_temp.sn('S'), pg_temp.k(s_new) - 10, pg_temp.k(s_new), 300, 300);
  -- the mark is written 4 s into its minute
  update plants.logins set status = 'ok', last_try = outcome, vendor_n = case when outcome = 'vendor' then 1 else 0 end,
         last_try_at = to_timestamp(pg_temp.k(tried) + 4) where username = 'quiet772';
end $$;
create function pg_temp.sent(k text) returns int language plpgsql as $$
begin
  perform public.email_sweep();
  return (select count(*)::int from public.email_queue where user_id = '00000000-0000-0000-0000-000000000772' and plant_id = pg_temp.pid() and kind = 'logger_stale'
                                                      and (data ? 'inverter') = (k = 'inverter'));
end $$;
-- the minute p_ts: the master reports, the slave repeats its last upload; saved, not stepped
create function pg_temp.save(p_ts bigint, p_new boolean default true, p_sn text default 'M') returns void language sql as $$
  insert into public.readings (plant_id, sn, ts, carried, device_time, status, pv_w, load_w, grid_w, batt_w, batt_soc, grid_volt_v)
  values (pg_temp.pid(), pg_temp.sn(p_sn), p_ts, not p_new,
          to_char(to_timestamp(case when p_new then p_ts - 5 else p_ts - 86400 end) at time zone 'Africa/Johannesburg', 'YYYY-MM-DD HH24:MI:SS'),
          '1', 0, 500, 0, 0, 80, 230);
  insert into public.agg_minute (plant_id, ts) values (pg_temp.pid(), p_ts) on conflict do nothing
$$;

-- 1. A short gap at the sweep, the old rule's false one: 3 minutes
select pg_temp.st(3, 3, 3, 1, 'ok', 1);
select pg_temp.eq('3 minutes: no plant notice', pg_temp.sent('plant'), 0);
select pg_temp.st(0, 3, 0, 0);
select pg_temp.eq('3 minutes: no inverter notice', pg_temp.sent('inverter'), 0);

-- 2. At the threshold by this run's clock, the minute still being read: the last finished is one
--    short of 60, so the reading in flight can't be beaten
select pg_temp.st(60, 60, 60, 1, 'ok', 1);
select pg_temp.eq('save in flight: plant, 60 by the clock and 59 finished: none', pg_temp.sent('plant'), 0);
select pg_temp.st(1, 60, 1, 1, 'ok', 1);
select pg_temp.eq('save in flight: inverter, 60 by the clock and 59 finished: none', pg_temp.sent('inverter'), 0);

-- 3. Saved, its step not run: the plant's state is still 60+ minutes old
select pg_temp.st(63, 63, 63, 1);
select pg_temp.save(pg_temp.k(0));
select pg_temp.eq('saved, not stepped: no plant notice', pg_temp.sent('plant'), 0);
select pg_temp.st(1, 63, 1, 1, 'ok', 0);
select pg_temp.save(pg_temp.k(0));
select pg_temp.eq('saved, not stepped: no inverter notice', pg_temp.sent('inverter'), 0);
-- the master's new row saved, not stepped: no say over the quiet slave, however often it happens
select pg_temp.st(1, 1, 63, 1, 'ok', 0);
select pg_temp.save(pg_temp.k(0));
select pg_temp.eq('master saved, not stepped: the quiet slave''s notice goes', pg_temp.sent('inverter'), 1);
-- the minute saved again after its step (a one-login run), with a newer reading
select pg_temp.st(60, 60, 60, 0);
select pg_temp.save(pg_temp.k(0));
select pg_temp.eq('saved again after its step: no plant notice', pg_temp.sent('plant'), 0);
select pg_temp.st(0, 60, 0, 0);
select pg_temp.save(pg_temp.k(0));
select pg_temp.eq('saved again after its step: no inverter notice', pg_temp.sent('inverter'), 0);
-- saved again after its step with the slave's newer reading; the next minute holds the master only
select pg_temp.st(1, 1, 63, 1);
select pg_temp.save(pg_temp.k(1), true, 'S');
select pg_temp.save(pg_temp.k(0));
select public.email_poll_step(pg_temp.k(0), '[]', array[pg_temp.pid()]) \g /dev/null
select pg_temp.eq('a newer reading in an already stepped minute, a minute on: no inverter notice', pg_temp.sent('inverter'), 0);
select pg_temp.st(1, 1, 124, 1);
select pg_temp.save(pg_temp.k(61), true, 'S');
select pg_temp.eq('... nothing newer in the 60 minutes: its notice goes', pg_temp.sent('inverter'), 1);
-- 4. Its step run: the reading is new
select pg_temp.st(63, 63, 63, 1);
select pg_temp.save(pg_temp.k(0));
select public.email_poll_step(pg_temp.k(0), '[]', array[pg_temp.pid()]) \g /dev/null
select pg_temp.eq('stepped with a new reading: no plant notice', pg_temp.sent('plant'), 0);

-- 5. 60 finished minutes with nothing new: once, for the plant and for an inverter, either pace
select pg_temp.st(60, 60, 60, 0);
select pg_temp.eq('60 minutes: one plant notice', pg_temp.sent('plant'), 1);
select pg_temp.eq('60 minutes: a second sweep sends no second one', pg_temp.sent('plant'), 1);
select pg_temp.eq('60 minutes: no inverter notice as well', pg_temp.sent('inverter'), 0);
select pg_temp.st(0, 60, 0, 0);
select pg_temp.eq('60 minutes: one notice for the master alone', pg_temp.sent('inverter'), 1);
select pg_temp.eq('60 minutes: a second sweep sends no second inverter one', pg_temp.sent('inverter'), 1);
select pg_temp.st(0, 0, 60, 0);
select pg_temp.eq('60 minutes: one notice for the 5-minute slave alone', pg_temp.sent('inverter'), 1);
-- 6. 59: none
select pg_temp.st(59, 59, 59, 0);
select pg_temp.eq('59 minutes: no plant notice', pg_temp.sent('plant'), 0);
select pg_temp.st(0, 59, 0, 0);
select pg_temp.eq('59 minutes: no inverter notice', pg_temp.sent('inverter'), 0);
select pg_temp.st(0, 0, 59, 0);
select pg_temp.eq('59 minutes: none for the 5-minute slave', pg_temp.sent('inverter'), 0);

-- 7. Every logger answers without an upload time: nothing is saved, so nothing is stepped. The
--    login's marked reads are the finished minutes, one back: the mark can land in the next minute
select pg_temp.st(61, 61, 61, 58);
select pg_temp.eq('no rows saved, login answered: one plant notice at 60 finished', pg_temp.sent('plant'), 1);
select pg_temp.st(60, 60, 60, 58);
select pg_temp.eq('no rows saved, login answered: none at 59 finished', pg_temp.sent('plant'), 0);
-- 8. Repeated rows (nothing new) step the plant: one notice
select pg_temp.st(60, 60, 60, 1);
select pg_temp.save(pg_temp.k(0), false);
select public.email_poll_step(pg_temp.k(0), '[]', array[pg_temp.pid()]) \g /dev/null
select pg_temp.eq('repeated readings for 60 minutes: one plant notice', pg_temp.sent('plant'), 1);

-- 9. SunSynk failing now: none. An outage over under 60 minutes ago: none
select pg_temp.st(120, 120, 120, 100, 'vendor');
select pg_temp.eq('SunSynk failing now: no plant notice', pg_temp.sent('plant'), 0);
select pg_temp.st(0, 120, 0, 0, 'vendor');
select pg_temp.eq('SunSynk failing now: no inverter notice', pg_temp.sent('inverter'), 0);
select pg_temp.st(120, 120, 120, 0);
update plants.brand_state set up_at = to_timestamp(pg_temp.k(59)) where brand = 'sunsynk';
select pg_temp.eq('outage over 59 minutes: no plant notice', pg_temp.sent('plant'), 0);
update plants.brand_state set up_at = to_timestamp(pg_temp.k(60)) where brand = 'sunsynk';
select pg_temp.eq('outage over 60 minutes: one', pg_temp.sent('plant'), 1);
select pg_temp.st(0, 120, 0, 0);
update plants.brand_state set up_at = to_timestamp(pg_temp.k(59)) where brand = 'sunsynk';
select pg_temp.eq('outage over 59 minutes: no inverter notice', pg_temp.sent('inverter'), 0);
-- Two owners' logins may read the plant (both with a seat); the first linked reads it
select pg_temp.st(120, 120, 120, 0);
insert into auth.users (id, email) values ('00000000-0000-0000-0000-000000000774', 'quiet2@t.test');
do $$ declare a uuid; l uuid := gen_random_uuid(); begin
  insert into billing.accounts (user_id, market) values ('00000000-0000-0000-0000-000000000774', 'ZA') returning id into a;
  insert into billing.grants (account, places, reason, starts_at) values (a, 1, 'test', now() - interval '1 hour');
  perform plants.link_login(a, 'sunsynk', 'quiet772b', jsonb_build_array(jsonb_build_object('id', '9772001', 'name', 'Quiet')), now(), 'owner', l);
  perform billing.set_chosen_plants(a, array[pg_temp.pid()], now());
end $$;
select pg_temp.eq('both logins may read it', (select count(*)::int from billing.reading_routes(now()) where plant = pg_temp.pid()), 2);
update private.plant_alert_state set started_at = null where plant_id = pg_temp.pid();
update plants.logins set last_try = 'vendor', last_try_at = now(), vendor_n = 1 where username = 'quiet772b';
select pg_temp.eq('the other login failing: one plant notice', pg_temp.sent('plant'), 1);
select pg_temp.st(0, 120, 0, 0);
select pg_temp.eq('the other login failing: one inverter notice', pg_temp.sent('inverter'), 1);
update plants.logins set last_try = 'ok', last_try_at = now(), vendor_n = 0 where username = 'quiet772b';
select pg_temp.st(120, 120, 120, 100, 'ok', 10);
select pg_temp.eq('its good read while the reader is untried: no plant notice', pg_temp.sent('plant'), 0);
select pg_temp.st(120, 120, 120, 0, 'vendor');
select pg_temp.eq('its good read while the reader fails: no plant notice', pg_temp.sent('plant'), 0);
select pg_temp.st(0, 120, 0, 0, 'vendor');
select pg_temp.eq('its good read while the reader fails: no inverter notice', pg_temp.sent('inverter'), 0);
-- 10. Ours failing, or poll stalled: none
select pg_temp.st(120, 120, 120, 100, 'ours');
select pg_temp.eq('our failure: no plant notice', pg_temp.sent('plant'), 0);
select pg_temp.st(120, 120, 120, 10, 'ok', 10);
select pg_temp.eq('poll stalled: no plant notice', pg_temp.sent('plant'), 0);
select pg_temp.st(10, 120, 10, 10, 'ok', 10);
select pg_temp.eq('poll stalled: no inverter notice', pg_temp.sent('inverter'), 0);
select pg_temp.st(10, 120, 10, 10);
select pg_temp.eq('steps stalled, login tried: no inverter notice', pg_temp.sent('inverter'), 0);
-- 11. Started again: 60 minutes from the start
select pg_temp.st(120, 120, 120, 0);
update private.plant_alert_state set started_at = pg_temp.k(59) where plant_id = pg_temp.pid();
select pg_temp.eq('started 59 minutes ago: no plant notice', pg_temp.sent('plant'), 0);
update private.plant_alert_state set started_at = pg_temp.k(60) where plant_id = pg_temp.pid();
select pg_temp.eq('started 60 minutes ago: one', pg_temp.sent('plant'), 1);
-- 12. Told before the migration: the flag stays, one back on the first new reading, nothing twice
select pg_temp.st(20, 20, 20, 1);
update private.plant_alert_state set stale = true, stale_key = 'logger_stale:' || plant_id || ':' || last_dev where plant_id = pg_temp.pid();
select pg_temp.eq('already told: no second notice', pg_temp.sent('plant'), 0);
select pg_temp.save(pg_temp.k(0));
select public.email_poll_step(pg_temp.k(0), '[]', array[pg_temp.pid()]) \g /dev/null
select pg_temp.eq('already told: one back', (select count(*)::int from public.email_queue where user_id = '00000000-0000-0000-0000-000000000772' and plant_id = pg_temp.pid() and kind = 'logger_back'), 1);
select pg_temp.eq('already told: nothing after it', pg_temp.sent('plant'), 0);

-- a step a minute ahead of this run's clock: its 60 finished minutes count
select pg_temp.st(59, 59, 59, -1);
select pg_temp.eq('60 finished minutes, 59 by the clock: one plant notice', pg_temp.sent('plant'), 1);
-- 13. SOLAR-774: one that can't be told does not make the sweep look up the reading logins
set local track_functions = 'all';
create function pg_temp.lookups() returns bigint language plpgsql as $$
declare b bigint; e bigint;
begin
  select coalesce(sum(calls), 0) into b from pg_stat_xact_user_functions where funcname in ('reading_routes', 'reading_routes_set');
  perform public.email_sweep();
  select coalesce(sum(calls), 0) into e from pg_stat_xact_user_functions where funcname in ('reading_routes', 'reading_routes_set');
  return e - b;
end $$;
select pg_temp.st(120, 120, 120, 0);
select pg_temp.eq('lookups: one that can be told looks them up', pg_temp.lookups() > 0, true);
select pg_temp.st(9000, 9000, 9000, 9000, 'ok', 9000);
update plants.logins set last_try_at = to_timestamp(pg_temp.k(9000)) where username = 'quiet772b';
select pg_temp.eq('lookups: login untried for days, none', pg_temp.lookups(), 0::bigint);
select pg_temp.st(9000, 9000, 9000, 9000);
update plants.logins set status = 'needs_reconnect' where username = 'quiet772';
select pg_temp.eq('lookups: login refused, none', pg_temp.lookups(), 0::bigint);
select pg_temp.st(0, 0, 0, 0);
insert into private.inverter_alert_state (plant_id, sn, last_dev, new_ts) values (pg_temp.pid(), '9772gone', pg_temp.k(9000), pg_temp.k(9000));
select pg_temp.eq('lookups: an inverter no longer on the plant, none', pg_temp.lookups(), 0::bigint);
select pg_temp.st(9000, 9000, 9000, 9000);
update billing.seats set closed_at = now(), close_reason = 'switched' where plant = pg_temp.pid() and closed_at is null;
select pg_temp.eq('lookups: locked, its login still answering, none', pg_temp.lookups(), 0::bigint);

do $$ declare f text; begin
  select string_agg(what, E'\n  ') into f from pg_temp.fails;
  if f is not null then raise exception E'failed:\n  %', f; end if;
  raise notice 'all % checks passed', (select count(*) from pg_temp.checks);
end $$;
rollback;
