#!/usr/bin/env node
// SOLAR-843: history.take hands out day steps one at a time across the fleet, HISTORY_DAY_GAP_S
// (default 8 s) apart. LOCAL database only, at the newest migration (STATE_DB_URL, local-db.mjs).
// Two plants, each on its own login, each with a 60-day import queued:
//   1. one take at T: one day step, not two (one per login was the old rule)
//   2. at T+1 s, the first still in flight: no day step; a kWh totals step still goes
//   3. the first done at T+2 s, a take at T+5 s: none (the gap); at T+9 s: the next day step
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
create temp table t_imp as select history.start(p, a, 'switch') as imp from t_ids;
-- day steps only at first: the kWh totals steps come back below
delete from history.totals where plant in (select p from t_ids);
-- nothing else on this database in flight or recently taken may hold the gate
update history.days set claimed_until = null where status = 'queued' and plant not in (select p from t_ids);
update history.days set taken_at = null where plant not in (select p from t_ids);

create temp table t_res (label text, pass boolean, detail text);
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

  update history.days set status = 'done', closed_at = t + interval '2 seconds', claim = null, claimed_until = null
   where id = first_id;
  w := history.take(0, 1, t + interval '5 seconds');
  d := (select count(*) from jsonb_array_elements(w) x where x->>'step' = 'day');
  insert into t_res values ('none within the gap', d = 0, w::text);

  w := history.take(0, 1, t + interval '9 seconds');
  d := (select count(*) from jsonb_array_elements(w) x where x->>'step' = 'day' and (x->>'plant')::bigint = any (ours));
  insert into t_res values ('the next after the gap', d = 1, w::text);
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
