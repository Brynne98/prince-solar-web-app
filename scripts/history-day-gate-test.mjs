#!/usr/bin/env node
// SOLAR-843: history.take hands out day steps one at a time across the fleet, HISTORY_DAY_GAP_S
// (default 8 s) apart. LOCAL database only, at the newest migration (STATE_DB_URL, local-db.mjs).
// Two plants, each on its own login, each with a 60-day import queued:
//   1. one take at T: one day step, not two (one per login was the old rule)
//   2. at T+1 s, the first still in flight: no day step; a kWh totals step still goes
//   3. at T+9 s, the first still in flight: none; done, at T+10 s: the next
//   4. that one done at once, at T+14 s: none (the gap); at T+19 s: the next
//   5. that one never done: none at T+60 s, the next at T+110 s (its 90 s claim ran out)
// All in one transaction, rolled back. Exit 0: all held. Exit 1: one did not.
import { psql } from './local-db.mjs';

const sql = String.raw`
begin;
insert into billing.switch_over (switched_at) values (now()) on conflict do nothing;
insert into public.app_config (key, value) values ('HISTORY_DAY_GAP_S', 8) on conflict (key) do update set value = excluded.value;
create temp table t_ids as
  select gen_random_uuid() as u, gen_random_uuid() as a, gen_random_uuid() as l, n from generate_series(1, 2) n;
alter table t_ids add column p bigint;
update t_ids set p = plants.plant_for('sunsynk', 'gate-' || u);
insert into auth.users (id, email, created_at) select u, 'gate-' || u || '@state.test', now() from t_ids;
insert into billing.accounts (id, user_id, market, created_at, trial_started_at, trial_ends_at)
  select a, u, 'ZA', now(), now(), now() + interval '7 days' from t_ids;
insert into plants.logins (id, account, user_id, brand, username, status, kind)
  select l, a, u, 'sunsynk', 'gate-' || u, 'ok', 'login' from t_ids;
insert into plants.login_plants (login, plant, plant_name, last_seen_at) select l, p, 'Gate ' || n, now() from t_ids;
insert into billing.seats (account, plant, chosen_at) select a, p, now() from t_ids;
create temp table t_res (label text, pass boolean, detail text);
-- SOLAR-1008: cron runs at :00, the worker can start calls at :20 through :40.
-- Pick a minute with no scheduled login. Isolate these cases from the import below.
do $$
declare
  t timestamptz;
  plant_id bigint := (select p from t_ids limit 1);
  share_id uuid;
  owner_id uuid := gen_random_uuid();
begin
  select x into strict t from generate_series(date_trunc('minute', now()) + interval '2 minutes', date_trunc('minute', now()) + interval '1 day', interval '1 minute') x
    where not exists (select 1 from public.sync_logins_due(extract(epoch from x)::bigint)) limit 1;
  insert into history.days(plant, day, kind, why, due_at, claimed_until)
    values (plant_id, current_date - 1, 'minutes', 'gap', t, t + interval '15 seconds');
  insert into t_res values ('day lease expires at :15', history.work_due(t), null);
  insert into t_res values ('take still waits for expiry', history.take(0, 1, t) = '[]'::jsonb, null);
  delete from history.days where plant = plant_id;
  insert into history.totals(plant, due_at, claimed_until) values (plant_id, t, t + interval '15 seconds');
  insert into t_res values ('totals lease expires at :15', history.work_due(t), null);
  update history.totals set due_at = t + interval '40 seconds' where plant = plant_id;
  insert into t_res values ('totals due at :40', history.work_due(t), null);
  update history.totals set due_at = t + interval '41 seconds' where plant = plant_id;
  insert into t_res values ('gate ends at :40 even if cron starts late', not history.work_due(t + interval '3 seconds'), null);
  delete from history.totals where plant = plant_id;

  select id into share_id from plants.logins where kind = 'share';
  if share_id is null then
    share_id := gen_random_uuid();
    insert into auth.users(id, email) values (owner_id, owner_id || '@state.test');
    insert into plants.logins(id, user_id, brand, username, status, kind)
      values (share_id, owner_id, 'sunsynk', 'gate-share', 'needs_reconnect', 'share');
  else
    update plants.logins set status = 'needs_reconnect' where id = share_id;
  end if;
  insert into plants.login_events(account_id, event, at) values (share_id, 'died', t + interval '12 seconds' - interval '55 minutes');
  insert into t_res values ('share crosses 55 min at :12', private.sync_due(t), null);
  insert into plants.login_events(account_id, event, at) values (share_id, 'died', t + interval '40 seconds' - interval '55 minutes');
  insert into t_res values ('share retry is strictly after 55 min', not private.sync_due(t), null);
end $$;
create temp table t_imp as select history.start(p, a, 'switch') as imp from t_ids;
-- day steps only at first: the kWh totals steps come back below
delete from history.totals where plant in (select p from t_ids);
-- nothing else on this database in flight or recently taken may hold the gate
update history.days set claimed_until = null where status = 'queued' and plant not in (select p from t_ids);
update history.days set taken_at = null where plant not in (select p from t_ids);


create function pg_temp.days(w jsonb) returns int language sql as $f$
  select count(*)::int from jsonb_array_elements(w) x where x->>'step' = 'day'
$f$;
create function pg_temp.finish(p_id bigint, p_at timestamptz) returns void language sql as $f$
  update history.days set status = 'done', closed_at = p_at, claim = null, claimed_until = null where id = p_id
$f$;
do $$
declare
  t timestamptz := date_trunc('second', now()) + interval '1 hour';
  w jsonb; d int; tot int; first_id bigint;
  ours bigint[] := array(select p from t_ids);
begin
  w := history.take(0, 1, t);
  d := (select count(*) from jsonb_array_elements(w) x where x->>'step' = 'day' and (x->>'plant')::bigint = any (ours));
  insert into t_res values ('one day step a take, across logins', d = 1, w::text);
  first_id := (select (x->>'id')::bigint from jsonb_array_elements(w) x where x->>'step' = 'day' limit 1);
  -- the other plant's kWh totals, due now
  insert into history.totals (plant, full_sweep, due_at)
  select p, true, t from t_ids where p <> (select d.plant from history.days d where d.id = first_id);

  w := history.take(0, 1, t + interval '1 second');
  d := (select count(*) from jsonb_array_elements(w) x where x->>'step' = 'day');
  insert into t_res values ('none while one is in flight', d = 0, w::text);
  tot := (select count(*) from jsonb_array_elements(w) x where x->>'step' = 'totals');
  insert into t_res values ('a totals step still goes', tot = 1, tot::text);

  -- past the gap, the first still in flight: none (the in-flight rule alone)
  w := history.take(0, 1, t + interval '9 seconds');
  insert into t_res values ('none in flight, past the gap', pg_temp.days(w) = 0, w::text);

  perform pg_temp.finish(first_id, t + interval '9.5 seconds');
  w := history.take(0, 1, t + interval '10 seconds');
  insert into t_res values ('the next once it is done and the gap is past', pg_temp.days(w) = 1, w::text);
  first_id := (select (x->>'id')::bigint from jsonb_array_elements(w) x where x->>'step' = 'day' limit 1);

  -- done at once, the gap not yet past: none (the gap rule alone)
  perform pg_temp.finish(first_id, t + interval '11 seconds');
  w := history.take(0, 1, t + interval '14 seconds');
  insert into t_res values ('none within the gap', pg_temp.days(w) = 0, w::text);

  w := history.take(0, 1, t + interval '19 seconds');
  insert into t_res values ('the next after the gap', pg_temp.days(w) = 1, w::text);

  -- that one never ends (its worker died): none until its claim runs out, then the next
  w := history.take(0, 1, t + interval '60 seconds');
  insert into t_res values ('a stuck step holds the gate while its claim lasts', pg_temp.days(w) = 0, w::text);
  w := history.take(0, 1, t + interval '110 seconds');
  insert into t_res values ('... and lets go when it runs out', pg_temp.days(w) = 1, w::text);
end $$;
select (case when pass then 'ok    ' else 'FAIL  ' end) || label || case when pass then '' else '  ' || left(coalesce(detail, ''), 300) end
  from t_res;
select 'failed ' || count(*) filter (where not pass) from t_res;
rollback;
`;

const r = psql(sql, ['-At']);
if (r.status !== 0) { console.error(r.stderr); process.exit(1); }
console.log(r.stdout.trim());
process.exit(/^failed 0$/m.test(r.stdout) ? 0 : 1);
