-- SOLAR-705: the plant's one answer (plants.now), rule by rule, from reports/rework-plant-state.md:
-- G1-G4, R1-R4, B1-B2, D1-D5. LOCAL database only, at the newest migration. One transaction, rolled back:
--   psql "$DB" -v ON_ERROR_STOP=1 -f scripts/sql/plant-state-journey-tests.sql
-- Exit 0: every check passed ("all N checks passed"). A failed check raises, so psql exits 3.

begin;
set client_min_messages = notice;
set local track_functions = 'all';   -- SOLAR-716 counts the grid reads of a build

create temp table t_results (n serial, label text, pass boolean, detail text);
create function pg_temp.ok(p_label text, p_cond boolean, p_detail text default null)
returns void language sql as $$
  insert into t_results (label, pass, detail) values (p_label, coalesce(p_cond, false), p_detail)
$$;

-- every time is fixed: noon today at the plant, so the day's start, yesterday's same minute and
-- midnight are known whatever the clock says when this runs
create temp table tz as select 'Africa/Johannesburg'::text as z,
  public.day_start_epoch_tz(public.today_tz('Africa/Johannesburg'), 'Africa/Johannesburg') as d0;
create function pg_temp.noon() returns bigint language sql as $$ select d0 + 43200 from tz $$;
create function pg_temp.at(p bigint) returns timestamptz language sql as $$ select to_timestamp(p) $$;
create function pg_temp.dt(p bigint) returns text language sql as $$
  select to_char(to_timestamp(p) at time zone (select z from tz), 'YYYY-MM-DD HH24:MI:SS') $$;

-- day partitions for the days used (as cron-gate does); rolled back with the rest
do $$ declare d date; t text; lo bigint; begin
  -- and 40 days back, for SOLAR-732's rolled-up day
  for d in select generate_series(public.today_tz('Africa/Johannesburg') - 8, public.today_tz('Africa/Johannesburg') + 1, interval '1 day')::date
           union select public.today_tz('Africa/Johannesburg') - x from generate_series(40, 41) x loop
    foreach t in array array['readings', 'strings'] loop
      lo := extract(epoch from d::timestamp)::bigint;
      if not exists (select 1 from pg_inherits i join pg_class c on c.oid = i.inhrelid
                      where i.inhparent = ('public.' || t)::regclass
                        and pg_get_expr(c.relpartbound, c.oid) = format('FOR VALUES FROM (''%s'') TO (''%s'')', lo, lo + 86400)) then
        begin
          execute format('create table public.%I partition of public.%I for values from (%s) to (%s)',
                         t || '_t' || to_char(d, 'YYYYMMDD'), t, lo, lo + 86400);
        exception when invalid_object_definition then null;   -- a wider partition holds that day
        end;
      end if;
    end loop;
  end loop;
end $$;

-- an owner on a paid Home plan with one plant chosen and read (as silent-inverter-tests)
create function pg_temp.plant(p_vendor text, p_name text default 'Journey') returns bigint language plpgsql as $$
declare u uuid := gen_random_uuid(); at timestamptz := now() - interval '1 day'; a uuid; l uuid := gen_random_uuid();
        p bigint := plants.plant_for('sunsynk', p_vendor); pr billing.prices;
begin
  insert into auth.users (id, email) values (u, p_name || p_vendor || '@state.test');
  insert into public.plant_config (plant_id) values (p) on conflict (plant_id) do nothing;
  insert into billing.accounts (user_id, market, created_at) values (u, 'ZA', at) returning id into a;
  perform plants.link_login(a, 'sunsynk', p_name || p_vendor,
    jsonb_build_array(jsonb_build_object('id', p_vendor, 'name', p_name)), at, 'owner', l);
  update plants.logins set last_try = 'ok', last_try_at = pg_temp.at(pg_temp.noon()), last_ok_at = pg_temp.at(pg_temp.noon()) where id = l;
  perform billing.set_chosen_plants(a, array[p], at);
  select * into pr from billing.prices where plan = 'home' and market = 'ZA' and interval = 'month' and offer is null and active_until is null;
  insert into billing.subscriptions (account, price, plan, currency, interval, amount_minor, extra_place_minor,
                                     status, started_at, billing_day, period_start, period_end)
  values (a, pr.id, 'home', 'ZAR', 'month', pr.amount_minor, pr.extra_place_minor, 'active', at,
          extract(day from at at time zone 'Africa/Johannesburg'), at, at + interval '1 month');
  update billing.accounts set trial_ends_at = least(trial_ends_at, at) where id = a and trial_started_at is not null;
  return p;
end $$;
create function pg_temp.login(p bigint) returns uuid language sql as $$
  select lp.login from plants.login_plants lp where lp.plant = p order by lp.login limit 1 $$;
create function pg_temp.inv(p bigint, sn text) returns void language sql as $$
  insert into private.inverters (sn, plant_id) values (sn, p) on conflict do nothing $$;
-- one reading: minute ts, the inverter's own upload time dev (null: undated)
create function pg_temp.rd(p bigint, sn text, ts bigint, dev bigint, volt double precision default 230,
                           batt double precision default null) returns void language sql as $$
  insert into public.readings (plant_id, sn, ts, device_time, status, grid_volt_v, batt_w, carried)
  values (p, sn, ts, case when dev is not null then pg_temp.dt(dev) end, 1, volt, batt, false)
  on conflict do nothing $$;
-- one reading with watts and charge (SOLAR-716's live sample); a second one in the same minute
-- replaces it, as a poll's save does
create function pg_temp.rl(p bigint, sn text, ts bigint, dev bigint, pv double precision, load double precision,
                           grid double precision, batt double precision, soc double precision) returns void language sql as $$
  insert into public.readings (plant_id, sn, ts, device_time, status, grid_volt_v, pv_w, load_w, grid_w, batt_w, batt_soc, carried)
  values (p, sn, ts, case when dev is not null then pg_temp.dt(dev) end, 1, 230, pv, load, grid, batt, soc, false)
  on conflict (sn, ts) do update set pv_w = excluded.pv_w, load_w = excluded.load_w, grid_w = excluded.grid_w,
    batt_w = excluded.batt_w, batt_soc = excluded.batt_soc, device_time = excluded.device_time $$;
create function pg_temp.am(p bigint, ts bigint, pv double precision, load double precision, grid double precision,
                           batt double precision default 0, soc double precision default 50, src text default null)
returns void language sql as $$
  insert into public.agg_minute (plant_id, ts, pv_w, load_w, batt_w, grid_w, soc, source)
  values (p, ts, pv, load, batt, grid, soc, src) on conflict do nothing $$;
-- a build at the test's moment; the triggers' own builds ran at the real clock, later than noon,
-- and a build never overwrites a later one, so theirs are set back first
-- the day rows (plants.day_energy) of every brand day row a test wrote, as the day job builds them
create function pg_temp.days(p bigint) returns void language sql as $$
  insert into plants.day_energy select r.* from public.plant_energy pe cross join lateral plants.day_figures(p, pe.period) r
   where pe.plant_id = p and pe.bucket = 'day' on conflict do nothing $$;
-- the figures' trends at a moment, with no today yet
create function pg_temp.figs(p bigint, t bigint) returns jsonb language sql as $$
  select plants.now_figures(p, pg_temp.at(t), plants.now_base(p, (pg_temp.at(t) at time zone plants.tz(p))::date), null, null, null) $$;
create function pg_temp.st(p bigint, at bigint default null) returns jsonb language sql as $$
  update plants.now set built_at = '-infinity' where plant = p;
  select plants.now_save(p, pg_temp.at(coalesce(at, pg_temp.noon()))) $$;

-- ---------------------------------------------------------------------------------------------
-- G1: grid now
-- ---------------------------------------------------------------------------------------------
do $$
declare p bigint := pg_temp.plant('990705001'); t bigint := pg_temp.noon(); s jsonb;
begin
  perform pg_temp.inv(p, 'GM1'); perform pg_temp.inv(p, 'GS1');
  -- the master's fresh upload reads 0 V; the slave's carried 5-minute-old row still reads 230 V
  perform pg_temp.rd(p, 'GM1', t - 60, t - 70, 0);
  perform pg_temp.rd(p, 'GS1', t - 60, t - 360, 230);
  s := pg_temp.st(p, t);
  perform pg_temp.ok('G1 the newest-dated vote wins: a fresh 0 V beats an old 230 V', s->'grid'->>'now' = 'off', s->>'grid');
  -- a low voltage (5 to 15 V) dated now is Off as well
  perform pg_temp.rd(p, 'GM1', t, t - 10, 8);
  s := pg_temp.st(p, t);
  perform pg_temp.ok('G1 a dated low voltage is Off', s->'grid'->>'now' = 'off', s->>'grid');
end $$;
do $$
declare p bigint := pg_temp.plant('990705002'); t bigint := pg_temp.noon(); s jsonb;
begin
  perform pg_temp.inv(p, 'GU1');
  perform pg_temp.rd(p, 'GU1', t - 60, null, 0);
  s := pg_temp.st(p, t);
  perform pg_temp.ok('G1 an undated 0 V is ignored', s->'grid'->>'now' = 'unknown', s->>'grid');
  perform pg_temp.rd(p, 'GU1', t, t - 20, 231);
  s := pg_temp.st(p, t);
  perform pg_temp.ok('G1 L1 over 100 V is On', s->'grid'->>'now' = 'on', s->>'grid');
  s := pg_temp.st(p, t + 660);
  perform pg_temp.ok('G1 evidence older than 10 min is Not known', s->'grid'->>'now' = 'unknown', s->>'grid');
end $$;

-- ---------------------------------------------------------------------------------------------
-- G2: per minute, the same rule; the brand's frequency only for a minute with no voltage
-- ---------------------------------------------------------------------------------------------
do $$
declare p bigint := pg_temp.plant('990705003'); t bigint := pg_temp.noon(); m jsonb;
begin
  perform pg_temp.inv(p, 'GF1');
  perform pg_temp.rd(p, 'GF1', t - 120, t - 130, 0);             -- dated 0 V: Off
  insert into public.inverter_history (plant_id, sn, ts, grid_fac_hz)
  values (p, 'GF1', t - 120, 50), (p, 'GF1', t - 60, 50);       -- the brand says 50 Hz both minutes
  select jsonb_object_agg(g.ts - t, g.present) into m from private.grid_minutes(p, t - 180, t) g;
  perform pg_temp.ok('G2 a minute with a stored voltage keeps it, not the frequency', (m->>'-120')::boolean is false, m::text);
  perform pg_temp.ok('G2 a minute with no voltage takes 40 Hz or more as On', (m->>'-60')::boolean is true, m::text);
end $$;

-- ---------------------------------------------------------------------------------------------
-- G3: kinds of grid off
-- ---------------------------------------------------------------------------------------------
do $$
declare p bigint := pg_temp.plant('990705004'); t bigint := pg_temp.noon(); s jsonb; i int;
begin
  perform pg_temp.inv(p, 'K1');
  perform pg_temp.rd(p, 'K1', t - 3600, t - 3600, 230);
  perform pg_temp.st(p, t - 3600);
  perform pg_temp.rd(p, 'K1', t, t - 5, 0);
  s := pg_temp.st(p, t);
  perform pg_temp.ok('G3 grid seen in the last 24 h, now Off: Outage', s->'grid'->>'kind' = 'outage', s->>'grid');
  perform pg_temp.ok('G3 the outage starts at the first Off minute after the last On', (s->'grid'->>'since')::bigint = t, s->>'grid');
  -- "Uses the grid" off: off-grid at once, no 24 h wait
  update public.plant_config set has_grid = false, features_source = 'user' where plant_id = p;
  s := pg_temp.st(p, t);
  perform pg_temp.ok('G3 Uses the grid off: off-grid at once', s->'grid'->>'kind' = 'off_grid' and s->'grid'->>'uses' = 'false', s->>'grid');
  -- switched on anyway: Grid on live; gone again: off-grid at once
  perform pg_temp.rd(p, 'K1', t + 60, t + 55, 230);
  s := pg_temp.st(p, t + 60);
  perform pg_temp.ok('G3 grid on anyway: the screens read Grid on', s->'grid'->>'kind' = 'grid' and s->'grid'->>'now' = 'on', s->>'grid');
  perform pg_temp.rd(p, 'K1', t + 120, t + 115, 0);
  s := pg_temp.st(p, t + 120);
  perform pg_temp.ok('G3 gone again: back to off-grid at once', s->'grid'->>'kind' = 'off_grid', s->>'grid');
  -- the owner's setting on: never the 24 h guess
  update public.plant_config set has_grid = true where plant_id = p;
  update plants.now set grid_off_n = 5000 where plant = p;
  s := pg_temp.st(p, t + 120);
  perform pg_temp.ok('G3 the owner''s setting wins over the 24 h guess', s->'grid'->>'kind' = 'outage', s->>'grid');
end $$;
do $$
declare p bigint := pg_temp.plant('990705005'); t bigint := pg_temp.noon(); s jsonb; i int;
begin
  -- not answered: off-grid only after 24 h of known-Off minutes (gaps do not count)
  perform pg_temp.inv(p, 'N1');
  perform pg_temp.rd(p, 'N1', t, t - 5, 0);
  s := pg_temp.st(p, t);
  update plants.now set grid_off_n = 1438 where plant = p;
  perform pg_temp.rd(p, 'N1', t + 60, t + 55, 0);
  s := pg_temp.st(p, t + 60);
  perform pg_temp.ok('G3 under 24 h of real Off minutes: still an outage', s->'grid'->>'kind' = 'outage', s->>'grid');
  s := pg_temp.st(p, t + 60);
  perform pg_temp.ok('G3 a minute counts once, however often it is built', (select grid_off_n from plants.now where plant = p) = 1439);
  perform pg_temp.rd(p, 'N1', t + 120, t + 115, 0);
  s := pg_temp.st(p, t + 120);
  perform pg_temp.ok('G3 24 h of real Off minutes: off-grid', s->'grid'->>'kind' = 'off_grid', s->>'grid');
  perform pg_temp.rd(p, 'N1', t + 180, t + 175, 230);
  s := pg_temp.st(p, t + 180);
  perform pg_temp.ok('G3 back on the first minute G1 says On', s->'grid'->>'kind' = 'grid', s->>'grid');
end $$;
do $$
declare p bigint := pg_temp.plant('990705006'); t bigint := pg_temp.noon(); s jsonb;
begin
  -- the 7-day ask: grid on 7 days straight with the setting off, asked once
  perform pg_temp.inv(p, 'A1');
  update public.plant_config set has_grid = false, features_source = 'user' where plant_id = p;
  perform pg_temp.rd(p, 'A1', t, t - 5, 230);
  perform pg_temp.st(p, t);
  update plants.now set grid_on_from = t - 7 * 86400 where plant = p;
  s := pg_temp.st(p, t);
  perform pg_temp.ok('G3 on 7 days with the setting off: asked', (s->'grid'->>'askBack')::boolean, s->>'grid');
  update public.plant_config set grid_ask_at = pg_temp.at(t) where plant_id = p;
  s := pg_temp.st(p, t);
  perform pg_temp.ok('G3 asked once: not again after the answer', not (s->'grid'->>'askBack')::boolean, s->>'grid');
end $$;

-- ---------------------------------------------------------------------------------------------
-- G4: grid down / back emails
-- ---------------------------------------------------------------------------------------------
create function pg_temp.grid_mail(p bigint, kind text) returns int language sql as $$
  select count(*)::int from public.email_queue q where q.plant_id = $1 and q.kind = $2 $$;
do $$
declare p bigint := pg_temp.plant('990705007'); q bigint := pg_temp.plant('990705008'); t bigint := pg_temp.noon(); i int; s jsonb;
begin
  perform pg_temp.inv(p, 'E1'); perform pg_temp.inv(q, 'E2');
  perform pg_temp.rd(p, 'E1', t, t - 5, 230); perform pg_temp.rd(q, 'E2', t, t - 5, 230);
  perform pg_temp.st(p, t); perform pg_temp.st(q, t);
  update public.plant_config set has_grid = false, features_source = 'user' where plant_id = q;
  -- the trigger's build runs at the real clock, which is before noon in the morning: build at noon
  perform pg_temp.st(q, t);
  -- first state taken silently, then off: q is a plant with "Uses the grid" off
  perform private.email_plant_apply(p, t, '{"present": true}'); perform private.email_plant_apply(q, t, '{"present": true}');
  perform private.email_plant_apply(p, t + 60, '{"present": true}'); perform private.email_plant_apply(q, t + 60, '{"present": true}');
  -- SOLAR-727: down on the first Off minute, one only while it stays off
  perform private.email_plant_apply(p, t + 120, '{"present": false}'); perform private.email_plant_apply(q, t + 120, '{"present": false}');
  perform pg_temp.ok('G4 down on the first Off minute', pg_temp.grid_mail(p, 'grid_down') = 1);
  -- a minute that says nothing neither counts nor breaks the outage
  perform private.email_plant_apply(p, t + 180, '{}'); perform private.email_plant_apply(q, t + 180, '{}');
  for i in 4 .. 5 loop
    perform private.email_plant_apply(p, t + i * 60, '{"present": false}'); perform private.email_plant_apply(q, t + i * 60, '{"present": false}');
  end loop;
  perform pg_temp.ok('G4 more Off minutes: still one down', pg_temp.grid_mail(p, 'grid_down') = 1);
  perform pg_temp.ok('G4 never for a plant with Uses the grid off', pg_temp.grid_mail(q, 'grid_down') = 0);
  -- the plant turns off-grid after the email went: "back" still goes, on the first On minute
  update public.plant_config set has_grid = false, features_source = 'user' where plant_id = p;
  perform pg_temp.st(p, t + 300);
  perform private.email_plant_apply(p, t + 360, '{"present": true}');
  perform pg_temp.ok('G4 back on the first On minute, even off-grid, as a down went out', pg_temp.grid_mail(p, 'grid_back') = 1);
  for i in 7 .. 9 loop perform private.email_plant_apply(p, t + i * 60, '{"present": true}'); end loop;
  perform pg_temp.ok('G4 more On minutes: still one back', pg_temp.grid_mail(p, 'grid_back') = 1);
end $$;
do $$
declare p bigint := pg_temp.plant('990705009'); t bigint := pg_temp.noon(); r jsonb;
begin
  -- the alert step's minute uses the one rule: an undated 0 V says nothing
  perform pg_temp.inv(p, 'E3');
  perform pg_temp.rd(p, 'E3', t, null, 0);
  insert into public.agg_minute (plant_id, ts, pv_w) values (p, t, 0);
  r := public.email_poll_step(t, '[]', array[p]);
  perform pg_temp.ok('G4 the alert step reads the one grid rule (undated 0 V: unknown)',
    (select s.grid_run_on from private.plant_alert_state s where s.plant_id = p) is null, r::text);
end $$;

-- ---------------------------------------------------------------------------------------------
-- R1, R2: inverters by their own uploads; the plant's status
-- ---------------------------------------------------------------------------------------------
do $$
-- now, not noon: the stored holds are the ones of now (private.hold_s), and noon may be past
declare p bigint := pg_temp.plant('990705010'); t bigint := (extract(epoch from now())::bigint / 60) * 60; s jsonb; i int;
begin
  perform pg_temp.inv(p, 'RM'); perform pg_temp.inv(p, 'RS');
  -- the master uploads every minute, the slave every 5 minutes (its rows carry the old upload)
  for i in 0 .. 29 loop
    perform pg_temp.rd(p, 'RM', t - 1740 + i * 60, t - 1750 + i * 60);
    perform pg_temp.rd(p, 'RS', t - 1740 + i * 60, t - 1800 + ((i / 5) * 300));
    perform pg_temp.am(p, t - 1740 + i * 60, 1000, 800, 0);
  end loop;
  -- their holds as the hourly job stores them (private.holds_refresh, SOLAR-790): 120 s and 375 s
  insert into plants.inverter_holds (plant_id, sn, live_s, history_s) values (p, 'RM', 120, 360), (p, 'RS', 375, 360);
  s := pg_temp.st(p, t);
  perform pg_temp.ok('R1 the rhythm is the stored hold and the poll''s minute: a master', (s->'inverters'->'RM'->>'rhythm')::int = 180, s->>'inverters');
  perform pg_temp.ok('R1 a slave', (s->'inverters'->'RS'->>'rhythm')::int = 435, s->>'inverters');
  perform pg_temp.ok('R2 every inverter on time: Live', s->>'status' = 'live', s->>'status');
  s := pg_temp.st(p, t + 190);
  perform pg_temp.ok('R1 the master past its rhythm: Late', s->'inverters'->'RM'->>'state' = 'late', s->>'inverters');
  perform pg_temp.ok('R1 the slave inside its rhythm: on time', s->'inverters'->'RS'->>'state' = 'on_time', s->>'inverters');
  perform pg_temp.ok('R2 some inverter late: Delayed', s->>'status' = 'delayed', s->>'status');
  perform pg_temp.ok('R1 the answer is due again when the next one turns', (select due_at from plants.now where plant = p) <= pg_temp.at(t + 600));
  -- a 15-minute logger's hold (900 s): 16 min after its upload it is on time; not reporting only past its hold (SOLAR-790)
  update plants.inverter_holds set live_s = 900 where plant_id = p and sn = 'RS';
  s := pg_temp.st(p, t + 700);
  perform pg_temp.ok('R1 a 900 s hold, seen 940 s ago: on time, not offline at 15 min', s->'inverters'->'RS'->>'state' = 'on_time', s->>'inverters');
  update plants.logins set last_try_at = pg_temp.at(t + 1000), last_ok_at = pg_temp.at(t + 1000) where id = pg_temp.login(p);
  s := pg_temp.st(p, t + 1000);
  perform pg_temp.ok('R1 no upload for 15 min: Not reporting', s->'inverters'->'RM'->>'state' = 'not_reporting', s->>'inverters');
  perform pg_temp.ok('R2 no inverter reporting: Offline', s->>'status' = 'offline', s->>'status');
  perform pg_temp.ok('R3 calls fine, readings old: inverters not uploading', s->>'reason' = 'not_uploading', s->>'reason');
end $$;
do $$
declare p bigint := pg_temp.plant('990705011'); q bigint := pg_temp.plant('990705012'); t bigint := pg_temp.noon(); s jsonb;
begin
  update history.imports set status = 'done' where plant = p and status = 'open';
  s := pg_temp.st(p, t);
  perform pg_temp.ok('R2 before the first reading: No reading yet', s->>'status' = 'no_reading', s->>'status');
  insert into history.imports (plant, reason, status, requested_at, floor_day, top_day)
  values (p, 'link', 'open', now(), current_date - 60, current_date - 1) on conflict do nothing;
  s := pg_temp.st(p, t);
  perform pg_temp.ok('R2 before the first reading while history loads: Setting up', s->>'status' = 'setting_up', s->>'status');
  -- unpaid: the seat closed
  update billing.seats set closed_at = pg_temp.at(t - 3600), close_reason = 'switched' where plant = q and closed_at is null;
  s := pg_temp.st(q, t);
  perform pg_temp.ok('R2 a paused (unpaid) plant: Paused', s->>'status' = 'paused', s->>'status');
end $$;
-- SOLAR-745: a plant with no reading, paused, resumed, then its first reading; one paused straight
-- after its first reading
do $$
declare p bigint := pg_temp.plant('990705745'); q bigint := pg_temp.plant('990705746'); t bigint := pg_temp.noon(); s jsonb;
begin
  update history.imports set status = 'done' where plant in (p, q) and status = 'open';
  -- landed before the pause (a paused plant's rows are refused), not yet built
  perform pg_temp.inv(q, 'Q745');
  perform pg_temp.rd(q, 'Q745', t + 30, t + 20);
  perform pg_temp.am(q, t + 30, 1000, 800, 0);
  create temp table seat745 on commit drop as select id, closed_at, close_reason from billing.seats where plant in (p, q) and closed_at is null;
  update billing.seats set closed_at = pg_temp.at(t - 3600), close_reason = 'switched' where id in (select id from seat745);
  s := pg_temp.st(p, t);
  perform pg_temp.ok('SOLAR-745 no reading, paused: Paused', s->>'status' = 'paused' and not (select first_read from plants.now where plant = p), s::text);
  s := pg_temp.st(q, t);
  perform pg_temp.ok('SOLAR-745 a reading later than the build''s moment is not yet one', not (select first_read from plants.now where plant = q), s::text);
  s := pg_temp.st(q, t + 60);
  perform pg_temp.ok('SOLAR-745 paused straight after its first reading: Paused, and kept as read', s->>'status' = 'paused' and (select first_read from plants.now where plant = q), s::text);
  update billing.seats x set closed_at = null, close_reason = null from seat745 k where x.id = k.id;
  s := pg_temp.st(p, t + 120);
  perform pg_temp.ok('SOLAR-745 resumed with no reading: No reading yet', s->>'status' = 'no_reading', s->>'status');
  s := pg_temp.st(q, t + 120);
  perform pg_temp.ok('SOLAR-745 resumed with a reading: Live', s->>'status' = 'live', s->>'status');
  perform pg_temp.inv(p, 'P745');
  perform pg_temp.rd(p, 'P745', t + 180, t + 170);
  perform pg_temp.am(p, t + 180, 1000, 800, 0);
  s := pg_temp.st(p, t + 180);
  perform pg_temp.ok('SOLAR-745 the first reading, the minute it lands: Live', s->>'status' = 'live' and (select first_read from plants.now where plant = p), s->>'status');
  delete from public.readings where plant_id = p;
  s := pg_temp.st(p, t + 240);
  perform pg_temp.ok('SOLAR-745 its readings gone: still one that has been read', (select first_read from plants.now where plant = p) and s->>'status' <> 'no_reading', s->>'status');
end $$;

-- ---------------------------------------------------------------------------------------------
-- R3, R4: the reason, and the login's word
-- ---------------------------------------------------------------------------------------------
do $$
declare p bigint := pg_temp.plant('990705013'); t bigint := pg_temp.noon(); l uuid; s jsonb;
begin
  l := pg_temp.login(p);
  perform pg_temp.inv(p, 'L1');
  perform pg_temp.rd(p, 'L1', t - 3600, t - 3600);
  -- SunSynk down for 10 min
  update plants.logins set last_try = 'vendor', last_try_at = pg_temp.at(t), last_ok_at = pg_temp.at(t - 900) where id = l;
  s := pg_temp.st(p, t);
  perform pg_temp.ok('R4 SunSynk failing for 10 min: SunSynk down', plants.login_word(l, pg_temp.at(t)) = 'not_answering');
  perform pg_temp.ok('R3 calls failing 10 min: SunSynk down', s->>'reason' = 'brand_down', s->>'reason');
  perform pg_temp.ok('R3 the plant and the login show the same', s->>'login' = 'not_answering', s->>'login');
  update plants.logins set last_ok_at = pg_temp.at(t - 300) where id = l;
  perform pg_temp.ok('R4 under 10 min failing: still OK', plants.login_word(l, pg_temp.at(t)) = 'ok');
  -- our side
  update plants.logins set last_try = 'ours', last_ok_at = pg_temp.at(t - 600) where id = l;
  s := pg_temp.st(p, t);
  perform pg_temp.ok('R4 our side failing: Couldn''t refresh', plants.login_word(l, pg_temp.at(t)) = 'couldnt_refresh');
  perform pg_temp.ok('R3 our side failing', s->>'reason' = 'our_side', s->>'reason');
  -- refused
  update plants.logins set status = 'needs_reconnect' where id = l;
  s := pg_temp.st(p, t);
  perform pg_temp.ok('R4 refused: Sign-in stopped', plants.login_word(l, pg_temp.at(t)) = 'needs_reconnect');
  perform pg_temp.ok('R3 every login refused: Login refused', s->>'reason' = 'login_refused', s->>'reason');
  -- reconnected: until the first good reading
  update plants.logins set status = 'ok', last_try = 'ok', last_ok_at = now() where id = l;
  perform pg_temp.ok('R4 just reconnected: Reconnected', plants.login_word(l) = 'reconnected');
  perform pg_temp.am(p, extract(epoch from now())::bigint + 60, 100, 100, 0);
  perform pg_temp.ok('R4 the first good reading ends Reconnected', plants.login_word(l) = 'ok');
  -- the plant gone from SunSynk
  update plants.login_plants set gone_at = now() where login = l and plant = p;
  s := pg_temp.st(p, t);
  perform pg_temp.ok('R3 plant no longer in SunSynk', s->>'reason' = 'plant_gone', s->>'reason');
end $$;
do $$
declare p bigint := pg_temp.plant('990705014'); t bigint := pg_temp.noon(); l uuid; l2 uuid := gen_random_uuid(); s jsonb;
begin
  -- one login refused, another fine: not "Login refused"
  l := pg_temp.login(p);
  perform pg_temp.inv(p, 'L2');
  perform pg_temp.rd(p, 'L2', t - 3600, t - 3600);
  insert into plants.logins (id, account, user_id, brand, kind, username, status, linked_at, last_try, last_try_at, last_ok_at)
  select l2, x.account, x.user_id, x.brand, 'login', 'second', 'ok', now(), 'ok', pg_temp.at(t), pg_temp.at(t)
    from plants.logins x where x.id = l;
  insert into plants.login_plants (login, plant, last_seen_at, linked_at) values (l2, p, now(), now());
  update plants.logins set status = 'needs_reconnect' where id = l;
  s := pg_temp.st(p, t);
  perform pg_temp.ok('R3 refused only once every login is refused', s->>'reason' = 'not_uploading', s->>'reason');
end $$;

do $$
declare p bigint := pg_temp.plant('990705024'); t bigint := pg_temp.noon(); l uuid; s jsonb; i int;
begin
  -- SOLAR-736: refused while the readings are still fresh: said at once, not in 15 min
  l := pg_temp.login(p);
  perform pg_temp.inv(p, 'RF');
  for i in 0 .. 9 loop
    perform pg_temp.rd(p, 'RF', t - 540 + i * 60, t - 545 + i * 60);
  end loop;
  s := pg_temp.st(p, t);
  perform pg_temp.ok('SOLAR-736 fresh readings, login fine: Live, no reason', s->>'status' = 'live' and s->>'reason' is null, s::text);
  update plants.logins set status = 'needs_reconnect' where id = l;
  s := pg_temp.st(p, t);
  perform pg_temp.ok('SOLAR-736 refused with fresh readings: Login refused at once', s->>'reason' = 'login_refused', s->>'reason');
  -- still loading its 60 days and nothing read yet: refused, not Setting up alone
  delete from public.readings where plant_id = p;
  delete from plants.now where plant = p;
  insert into history.imports (plant, reason, status, requested_at, floor_day, top_day)
  values (p, 'link', 'open', now(), current_date - 60, current_date - 1) on conflict do nothing;
  s := pg_temp.st(p, t);
  perform pg_temp.ok('SOLAR-736 refused while history loads: Login refused', s->>'status' = 'setting_up' and s->>'reason' = 'login_refused', s::text);
end $$;

do $$
declare p bigint := pg_temp.plant('990705025'); a uuid; s jsonb;
begin
  -- SOLAR-738: a plant switched out (or in) is due at once, not at its old due time
  perform pg_temp.inv(p, 'SW');
  s := pg_temp.st(p);
  update plants.now set due_at = now() + interval '4 minutes' where plant = p;
  select se.account into a from billing.seats se where se.plant = p and se.closed_at is null;
  perform billing.write_seats(a, array[]::bigint[], now());
  perform pg_temp.ok('SOLAR-738 a seat change makes the plant''s state due now',
    (select n.due_at <= now() from plants.now n where n.plant = p), (select n.due_at::text from plants.now n where n.plant = p));
end $$;

-- ---------------------------------------------------------------------------------------------
-- B1, B2: the battery
-- ---------------------------------------------------------------------------------------------
do $$
declare p bigint := pg_temp.plant('990705015'); t bigint := pg_temp.noon(); s jsonb;
begin
  perform pg_temp.inv(p, 'B1');
  update public.plant_config set battery_kwh = 10, battery_reserve_pct = 20 where plant_id = p;
  perform pg_temp.rl(p, 'B1', t, t - 5, 0, 500, 0, 3, 60);
  s := pg_temp.st(p, t);
  perform pg_temp.ok('B1 SunSynk''s sign with no threshold: 3 W is charging', s->'battery'->>'dir' = 'charging', s->>'battery');
  perform pg_temp.ok('B1 per inverter the same', s->'inverters'->'B1'->>'batt' = 'charging', s->>'inverters');
  perform pg_temp.ok('B2 under 200 W: no time to full', s->'battery'->'toFull' = 'null', s->>'battery');
  perform pg_temp.rl(p, 'B1', t, t - 5, 0, 500, 0, -2000, 60);
  s := pg_temp.st(p, t);
  perform pg_temp.ok('B1 -2000 W is discharging', s->'battery'->>'dir' = 'discharging', s->>'battery');
  perform pg_temp.ok('B2 time to empty from charge, reserve and size', (s->'battery'->>'toEmpty')::int = 120, s->>'battery');
  update public.plant_config set battery_kwh = null where plant_id = p;
  s := pg_temp.st(p, t);
  perform pg_temp.ok('B2 no size: no time to empty', s->'battery'->'toEmpty' = 'null', s->>'battery');
  perform pg_temp.rl(p, 'B1', t, t - 5, 0, 500, 0, null, 60);
  s := pg_temp.st(p, t);
  perform pg_temp.ok('B1 no reading: Not known, never Idle', s->'battery'->>'dir' = 'unknown', s->>'battery');
end $$;

-- ---------------------------------------------------------------------------------------------
-- D1-D3: the plant's day, midnight, today's figures
-- ---------------------------------------------------------------------------------------------
do $$
declare p bigint := pg_temp.plant('990705016'); t bigint := pg_temp.noon(); d0 bigint := (select d0 from tz); s jsonb; i int;
begin
  perform pg_temp.inv(p, 'D1');
  update public.plant_config set tariff_import = 2 where plant_id = p;
  -- yesterday's last minutes only
  perform pg_temp.rd(p, 'D1', d0 - 60, d0 - 65);
  perform pg_temp.am(p, d0 - 60, 0, 600, 600);
  s := pg_temp.st(p, d0 + 5);
  perform pg_temp.ok('D1 the plant''s own day', s->>'day' = public.today_tz('Africa/Johannesburg')::text, s->>'day');
  perform pg_temp.ok('D1 the next midnight is sent', (s->>'nextMidnight')::bigint = d0 + 86400, s->>'nextMidnight');
  perform pg_temp.ok('D2 at midnight today''s figures are a dash, not yesterday''s', s->'figures'->'today' = 'null', s->'figures'->>'today');
  perform pg_temp.ok('D2 the answer is due again at the next midnight at the latest', (select due_at from plants.now where plant = p) <= pg_temp.at(d0 + 86400));
  -- from minute 1, the minute data: 60 minutes of 6 kW made, 3 kW home, 1 kW bought
  for i in 0 .. 59 loop perform pg_temp.am(p, d0 + 6 * 3600 + i * 60, 6000, 3000, 1000); end loop;
  s := pg_temp.st(p, t);
  perform pg_temp.ok('D3 solar from the minute data', (s->'figures'->'today'->>'pv')::numeric = 6, s->'figures'->>'today');
  perform pg_temp.ok('D3 home from the minute data', (s->'figures'->'today'->>'load')::numeric = 3, s->'figures'->>'today');
  perform pg_temp.ok('D3 imported from the minute data', (s->'figures'->'today'->>'imp')::numeric = 1, s->'figures'->>'today');
  perform pg_temp.ok('D3 saved = (home - imported) x rate, no export income', (s->'figures'->'today'->>'saved')::numeric = 4, s->'figures'->>'today');
  perform pg_temp.ok('D3 independence = 1 - imported / home, a whole %', (s->'figures'->'today'->>'independence')::numeric = 67, s->'figures'->>'today');
end $$;
do $$
declare p bigint := pg_temp.plant('990705017'); t bigint := pg_temp.noon(); d0 bigint := (select d0 from tz); s jsonb; i int;
begin
  perform pg_temp.am(p, d0 + 60, 0, 0, 0);
  s := pg_temp.st(p, t);
  perform pg_temp.ok('D3 independence shown only once home is above 0', s->'figures'->'today'->'independence' = 'null', s->'figures'->>'today');
  for i in 1 .. 60 loop perform pg_temp.am(p, t - 60 * i, 0, 600, 900); end loop;
  s := pg_temp.st(p, t);
  perform pg_temp.ok('D3 independence kept between 0 and 100%', (s->'figures'->'today'->>'independence')::numeric = 0, s->'figures'->>'today');
end $$;

-- ---------------------------------------------------------------------------------------------
-- D4: trends
-- ---------------------------------------------------------------------------------------------
do $$
declare p bigint := pg_temp.plant('990705018'); t bigint := pg_temp.noon(); d0 bigint := (select d0 from tz); y bigint; s jsonb;
begin
  y := d0 - 86400;
  perform pg_temp.inv(p, 'T1');
  -- yesterday morning: readings for 80% of the minutes up to noon
  insert into public.readings (plant_id, sn, ts, device_time, status)
  select p, 'T1', m, pg_temp.dt(m), 1 from generate_series(y, y + 43200, 60) m where (m - y) / 60 % 5 <> 0;
  insert into public.agg_minute (plant_id, ts, pv_w, load_w, grid_w)
  select p, m, 1000, 500, 0 from generate_series(y, y + 43200, 60) m;
  insert into public.agg_minute (plant_id, ts, pv_w, load_w, grid_w)
  select p, m, 1500, 500, 0 from generate_series(d0, d0 + 43200, 60) m;
  s := pg_temp.st(p, t);
  perform pg_temp.ok('D4 under 90% of yesterday''s minutes: No data for yesterday', (s->'figures'->'today'->'trend'->>'none')::boolean, s->'figures'->'today'->>'trend');
  -- the missing fifth filled: 100%
  insert into public.readings (plant_id, sn, ts, device_time, status)
  select p, 'T1', m, pg_temp.dt(m), 1 from generate_series(y, y + 43200, 60) m where (m - y) / 60 % 5 = 0;
  update plants.now set trends_at = null where plant = p;
  s := pg_temp.st(p, t);
  perform pg_temp.ok('D4 today against yesterday up to the same minute, in %', (s->'figures'->'today'->'trend'->'pv'->>'pct')::numeric = 50
    and s->'figures'->'today'->'trend'->'pv'->>'as' = 'pct', s->'figures'->'today'->>'trend');
  perform pg_temp.ok('D4 Independence as % too', s->'figures'->'today'->'trend'->'independence'->>'as' = 'pct', s->'figures'->'today'->>'trend');
  -- 200% or more: kWh
  update public.agg_minute set pv_w = 4000 where plant_id = p and ts >= d0;
  -- today's part of a trend is the cards' today (SOLAR-715), summed again as a refill would
  update plants.now set trends_at = null, sums = null where plant = p;
  s := pg_temp.st(p, t);
  perform pg_temp.ok('D4 kWh in place of % at 200% or more', s->'figures'->'today'->'trend'->'pv'->>'as' = 'delta', s->'figures'->'today'->>'trend');
  perform pg_temp.ok('D4 sent with the figures, in the one answer', s->'figures'->'today' ? 'trend');
end $$;

-- SOLAR-729: today's ratios from the kWh as sent: 0.049 kWh goes out as 0.05 and prints 0.1, so
-- Independence is 90% of 1.0 kWh, not 100%
do $$
declare p bigint := pg_temp.plant('990729002'); t bigint := pg_temp.noon(); d0 bigint := (select d0 from tz); s jsonb;
begin
  perform pg_temp.inv(p, 'R2');
  insert into public.agg_minute (plant_id, ts, pv_w, load_w, grid_w)
  select p, m, 1000, 1000, 49 from generate_series(t - 3600, t - 60, 60) m;
  s := pg_temp.st(p, t);
  perform pg_temp.ok('SOLAR-729 today''s independence from the kWh as sent', (s->'figures'->'today'->>'imp')::numeric = 0.05
    and (s->'figures'->'today'->>'load')::numeric = 1 and (s->'figures'->'today'->>'independence')::numeric = 90, s->'figures'->>'today');
end $$;

-- SOLAR-729: figures and trends from the values as shown. 538820 on 1 Dec: yesterday nothing
-- imported, today 0.03 kWh, which prints 0.0 kWh: Independence 100% and both badges flat.
do $$
declare p bigint := pg_temp.plant('990729001'); t bigint := pg_temp.noon(); d0 bigint := (select d0 from tz); y bigint; s jsonb;
begin
  y := d0 - 86400;
  perform pg_temp.inv(p, 'R1');
  insert into public.readings (plant_id, sn, ts, device_time, status)
  select p, 'R1', m, pg_temp.dt(m), 1 from generate_series(y, y + 43200, 60) m;
  insert into public.agg_minute (plant_id, ts, pv_w, load_w, grid_w)
  select p, m, 1000, 500, 0 from generate_series(y, y + 43200, 60) m;
  -- today: 150 W from the grid for 12 minutes, 0.03 kWh
  insert into public.agg_minute (plant_id, ts, pv_w, load_w, grid_w)
  select p, m, 1000, 500, case when m < d0 + 720 then 150 else 0 end from generate_series(d0, d0 + 43200, 60) m;
  s := pg_temp.st(p, t);
  perform pg_temp.ok('SOLAR-729 Imported 0.0 kWh is Independence 100%', (s->'figures'->'today'->>'imp')::numeric < 0.05
    and (s->'figures'->'today'->>'imp')::numeric > 0 and (s->'figures'->'today'->>'independence')::numeric = 100, s->'figures'->>'today');
  perform pg_temp.ok('SOLAR-729 0.0 against 0.0 kWh imported is flat', (s->'figures'->'today'->'trend'->'imp'->>'delta')::numeric = 0
    and (s->'figures'->'today'->'trend'->'imp'->>'pct')::numeric = 0, s->'figures'->'today'->>'trend');
  perform pg_temp.ok('SOLAR-729 100% against 100% is flat', (s->'figures'->'today'->'trend'->'independence'->>'pct')::numeric = 0
    and (s->'figures'->'today'->'trend'->'independence'->>'prev')::numeric = 100, s->'figures'->'today'->>'trend');
  perform pg_temp.ok('SOLAR-729 saved from the shown kWh, as printed', (plants.day_ratios(6, 0.06, 2)).saved = 12
    and (plants.day_ratios(20000, 0, 1)).saved = 20000 and (plants.day_ratios(10040, 0, 1)).saved = 10000);
  perform pg_temp.ok('SOLAR-729 independence a whole %', (plants.day_ratios(3, 1, null)).independence = 67);
  perform pg_temp.ok('SOLAR-729 kWh as energyParts prints it', plants.shown_kwh(0.04) = 0 and plants.shown_kwh(0.05) = 0.1
    and plants.shown_kwh(999.94) = 999.9 and plants.shown_kwh(1004.6) = 1000 and plants.shown_kwh(1005) = 1010
    and plants.shown_kwh(1004.95) = 1010);
  -- the emails: the same figures, from the same rule
  insert into plants.day_energy (plant_id, day, pv, load, imp, exp, chg, dischg, pv_home, pv_batt, pv_grid, batt_home,
                                 batt_grid, grid_home, grid_batt, measured, independence, final, has_batt, has_grid)
  values (p, current_date - 5, 10, 6, 0.03, 0, 0, 0, 6, 0, 0, 0, 0, 0, 0, true, 100, true, true, true);
  s := public.period_figures(p, current_date - 5, current_date - 5);
  perform pg_temp.ok('SOLAR-729 the emails: Imported 0.0 kWh, Independence 100%', (s->>'import_kwh')::numeric = 0
    and (s->>'home_kwh')::numeric = 6 and (s->>'independence_pct')::numeric = 100, s::text);
end $$;

-- ---------------------------------------------------------------------------------------------
-- SOLAR-754: Saved's % comes from the shown kWh, before its rand are rounded, so with no grid use
-- it is Home's %, and both go over to an amount together. Its amount and earlier figure stay the
-- whole rand the card prints. 495944 on 2 Dec: Home 38%, Saved 37%.
-- ---------------------------------------------------------------------------------------------
do $$
declare t jsonb; bad text; i int; a float8; b float8; ia float8; ib float8; r float8;
        p bigint := pg_temp.plant('990754001', 'Saved'); d date := public.today_tz((select z from tz));
begin
  t := plants.figure_trends(array[60, 51.3, 0], array[60, 37.3, 0], 3.4);
  perform pg_temp.ok('SOLAR-754 37.3 to 51.3 kWh, no grid: 37.5% on Home and Saved',
    (t->'load'->>'pct')::numeric = 37.5 and (t->'saved'->>'pct')::numeric = 37.5 and t->'saved'->>'as' = 'pct', t::text);
  -- R 127 (126.82) and R 174 (174.42) on the cards
  perform pg_temp.ok('SOLAR-754 ... its amount and earlier figure the whole rand shown',
    (t->'saved'->>'prev')::numeric = 127 and (t->'saved'->>'delta')::numeric = 47, t::text);
  perform pg_temp.ok('SOLAR-754 ... Home as before',
    t->'load' = jsonb_build_object('as', 'pct', 'pct', 37.5, 'delta', 14, 'prev', 37.3), t::text);

  -- no grid use: the same % and the same way of showing it, for any kWh, MWh and rate
  bad := null;
  for i in 1..20000 loop
    a := random() * power(10, random() * 6 - 1); b := random() * power(10, random() * 6 - 1);
    -- shown kWh close to each other, and on the 200% edge, where a float would tip it
    if i % 4 = 1 then b := a * (0.9 + random() * 0.2); elsif i % 4 = 2 then b := round(a::numeric, 1); a := b * 3; end if;
    r := case when i % 3 = 0 then round((0.01 + random() * 9)::numeric, 2) when i % 3 = 1 then 3.4 else random() * 5 + 0.001 end;
    -- an import that prints 0.0 is none
    t := plants.figure_trends(array[0, a, random() * 0.04], array[0, b, 0], r);
    if t->'load'->'as' is distinct from t->'saved'->'as' or t->'load'->'pct' is distinct from t->'saved'->'pct' then
      bad := format('%s to %s at %s: %s', b, a, r, t); exit;
    end if;
    -- the amount is the difference of the two rand figures as printed, never against the %
    if (t->'saved'->>'prev')::float8 is distinct from (plants.day_ratios(b, 0, r)).saved
       or (t->'saved'->>'delta')::float8 is distinct from (plants.day_ratios(a, 0, r)).saved - (plants.day_ratios(b, 0, r)).saved
       or (t->'saved'->>'kwh')::numeric is distinct from round((t->'load'->>'delta')::numeric, 1)
       or (t->'saved'->>'delta')::float8 * coalesce((t->'saved'->>'pct')::float8, 1) < 0 then
      bad := format('rand: %s to %s at %s: %s', b, a, r, t); exit;
    end if;
  end loop;
  perform pg_temp.ok('SOLAR-754 20,000 random pairs with no grid use: Home and Saved agree', bad is null, bad);

  -- grid used in both: 10.0 - 4.0 = 6.0 kWh against 8.0 - 3.0 = 5.0 kWh is 20%
  t := plants.figure_trends(array[0, 10, 4], array[0, 8, 3], 3.4);
  perform pg_temp.ok('SOLAR-754 with grid use: the % of the kWh the grid did not supply',
    t->'saved' = jsonb_build_object('as', 'pct', 'pct', 20, 'delta', 3, 'prev', 17, 'kwh', 1) and (t->'load'->>'pct')::numeric = 25, t::text);
  bad := null;
  for i in 1..5000 loop
    a := round((random() * 900)::numeric, 1); b := round((random() * 900)::numeric, 1);
    ia := round((random() * a)::numeric, 1); ib := round((random() * b)::numeric, 1);
    t := plants.figure_trends(array[0, a, ia], array[0, b, ib], 2.75)->'saved';
    -- 0.051: to 0.1%, a tie either way (Home's own rounding)
    if b > ib and coalesce(abs((t->>'pct')::numeric -
       100 * ((a::numeric - ia::numeric) - (b::numeric - ib::numeric)) / (b::numeric - ib::numeric)), 1) > 0.051 then
      bad := format('%s-%s to %s-%s: %s', b, ib, a, ia, t); exit;
    end if;
  end loop;
  perform pg_temp.ok('SOLAR-754 5,000 random pairs with grid use: the right %', bad is null, bad);
  -- what grid use left counts as the same kWh with none: 1.2 - 1.0 to 1.6 - 1.0 is 0.2 to 0.6
  -- kWh, at 200% (binary 1.2 - 1.0 is a hair under 0.2)
  t := plants.figure_trends(array[0, 1.6, 1], array[0, 1.2, 1], 100);
  perform pg_temp.ok('SOLAR-754 ... the same as that many kWh with no grid use',
    t->'saved' = plants.figure_trends(array[0, 0.6, 0], array[0, 0.2, 0], 100)->'saved'
    and (t->'saved'->>'pct')::numeric = 200 and (t->'saved'->>'delta')::numeric = 40, t::text);
  -- all of it from the grid, then less: from nothing
  t := plants.figure_trends(array[0, 10, 4], array[0, 8, 8], 3.4);
  perform pg_temp.ok('SOLAR-754 nothing saved before: the amount, no %', t->'saved'->>'as' = 'delta'
    and t->'saved'->'pct' = 'null' and (t->'saved'->>'delta')::numeric = 20 and (t->'saved'->>'prev')::numeric = 0, t::text);
  perform pg_temp.ok('SOLAR-754 nothing saved in either: flat',
    plants.figure_trends(array[0, 5, 5], array[0, 8, 9], 3.4)->'saved' = '{"as":"pct","pct":0,"delta":0,"prev":0,"kwh":0}'::jsonb);
  -- zero base
  t := plants.figure_trends(array[0, 4, 0], array[0, 0, 0], 3.4);
  perform pg_temp.ok('SOLAR-754 no home use before: both an amount', t->'load'->>'as' = 'delta' and t->'saved'->>'as' = 'delta'
    and t->'saved'->'pct' = 'null' and (t->'saved'->>'delta')::numeric = 14 and (t->'saved'->>'prev')::numeric = 0, t::text);
  t := plants.figure_trends(array[0, 0, 0], array[0, 4, 0], 3.4);
  perform pg_temp.ok('SOLAR-754 to nothing: -100% on both', (t->'load'->>'pct')::numeric = -100 and (t->'saved'->>'pct')::numeric = -100
    and (t->'saved'->>'delta')::numeric = -14, t::text);
  -- the 200% switch: 1.4 to 4.2 kWh at R 1 printed R 1 to R 4 (300%) and 1.4 to 4.1 R 1 to R 4 too,
  -- so Saved switched when Home had not
  t := plants.figure_trends(array[0, 4.1, 0], array[0, 1.4, 0], 1);
  perform pg_temp.ok('SOLAR-754 under 200%: both a %', t->'load'->>'as' = 'pct' and t->'saved'->>'as' = 'pct'
    and t->'saved'->'pct' = t->'load'->'pct' and (t->'saved'->>'delta')::numeric = 3, t::text);
  t := plants.figure_trends(array[0, 4.3, 0], array[0, 1.4, 0], 1);
  perform pg_temp.ok('SOLAR-754 over 200%: both an amount, Saved''s in whole rand', t->'load'->>'as' = 'delta'
    and t->'saved'->>'as' = 'delta' and (t->'load'->>'delta')::numeric = 2.9 and (t->'saved'->>'delta')::numeric = 3, t::text);
  -- the same rand both times: the % is Home's; over 200% the amount is R 0
  t := plants.figure_trends(array[0, 5.3, 0], array[0, 5.2, 0], 1);
  perform pg_temp.ok('SOLAR-754 R 5 both times: Home''s %', (t->'load'->>'pct')::numeric = 1.9 and t->'saved'
    = '{"as":"pct","pct":1.9,"delta":0,"prev":5,"kwh":0.1}'::jsonb, t::text);
  t := plants.figure_trends(array[0, 0.4, 0], array[0, 0.1, 0], 1);
  perform pg_temp.ok('SOLAR-754 R 0 both times, over 200%: an amount of R 0', t->'load'->>'as' = 'delta'
    and t->'saved' = '{"as":"delta","pct":300,"delta":0,"prev":0,"kwh":0.3}'::jsonb, t::text);
  -- no rate
  perform pg_temp.ok('SOLAR-754 no rate: no Saved trend', plants.figure_trends(array[0, 5, 0], array[0, 4, 0], null)->'saved' = 'null'
    and plants.figure_trends(array[0, 5, 0], array[0, 4, 0], 0)->'saved' = 'null');
  -- MWh and R 10,000: 1.23 MWh to 1.35 MWh is 9.8%; R 33,000 to R 36,200 (printed to R 100) was 9.7%
  t := plants.figure_trends(array[0, 1345.6, 0], array[0, 1230.3, 0], 26.8);
  perform pg_temp.ok('SOLAR-754 MWh and R 10,000 up', (t->'load'->>'pct')::numeric = 9.8 and (t->'saved'->>'pct')::numeric = 9.8
    and (t->'saved'->>'prev')::numeric = 33000 and (t->'saved'->>'delta')::numeric = 3200, t::text);
  -- Independence unchanged
  perform pg_temp.ok('SOLAR-754 Independence as before', plants.figure_trends(array[0, 10, 4], array[0, 8, 2], 3.4)->'independence'
    = '{"as":"pct","pct":-15,"prev":75}'::jsonb);

  -- the report emails (public.period_trends) and the app (plants.now_save's answer): the same rule
  update public.plant_config set tariff_import = 3.4 where plant_id = p;
  insert into plants.day_energy (plant_id, day, pv, load, imp, exp, chg, dischg, pv_home, pv_batt, pv_grid, batt_home,
                                 batt_grid, grid_home, grid_batt, measured, independence, final, has_batt, has_grid)
  select p, x.day, 60, x.load, 0, 0, 0, 0, x.load, 0, 0, 0, 0, 0, 0, true, 100, true, true, true
    from (values (d - 20, 37.3), (d - 19, 51.3)) x(day, load);
  t := public.period_trends(p, d - 19, d - 19, d - 20, d - 20);
  perform pg_temp.ok('SOLAR-754 the emails: 37.5% on both', (t->'load'->>'pct')::numeric = 37.5 and (t->'saved'->>'pct')::numeric = 37.5
    and (t->'saved'->>'prev')::numeric = 127, t::text);
  perform pg_temp.inv(p, 'S754');
  insert into public.readings (plant_id, sn, ts, device_time, status)
  select p, 'S754', m, pg_temp.dt(m), 1 from generate_series((select d0 from tz) - 86400, (select d0 from tz) - 86400 + 43200, 60) m;
  insert into public.agg_minute (plant_id, ts, pv_w, load_w, grid_w)
  select p, m, 5000, 37300.0 / 12.0166667, 0 from generate_series((select d0 from tz) - 86400, (select d0 from tz) - 86400 + 43200, 60) m
  union all
  select p, m, 5000, 51300.0 / 12.0166667, 0 from generate_series((select d0 from tz), (select d0 from tz) + 43200, 60) m;
  update plants.now set trends_at = null, sums = null where plant = p;
  t := pg_temp.st(p, pg_temp.noon())->'figures'->'today'->'trend';
  perform pg_temp.ok('SOLAR-754 the app: 37.5% on both', (t->'load'->>'pct')::numeric = 37.5 and (t->'saved'->>'pct')::numeric = 37.5
    and (t->'saved'->>'prev')::numeric = 127, t::text);
end $$;

-- ---------------------------------------------------------------------------------------------
-- D4, SOLAR-708: the month trend's matching day 31 days back, after the rollups. The same data
-- kept three ways: every minute row (M), only the five-minute rows (F: agg_minute and readings
-- both rolled up, as on a plant with no readings that day), and readings from 00:00 UTC with
-- agg_minute from 06:40 local, five-minute rows before (H: today's production case). The month
-- figure is the same for all three, and not "none". Since SOLAR-793 the month compares whole
-- finished days only, so the matching day's rows (and how thin they are) change nothing; the
-- slice sums here still serve today's trend.
-- ---------------------------------------------------------------------------------------------
do $$
declare t bigint := pg_temp.noon(); d0 bigint := (select tz.d0 from tz); zn text := (select tz.z from tz);
        d date := public.today_tz((select tz.z from tz)); pa date; pz date; ps date; cs date; a_lo bigint;
        pm bigint := pg_temp.plant('990708001', 'MonthM'); pf bigint := pg_temp.plant('990708002', 'MonthF');
        ph bigint := pg_temp.plant('990708003', 'MonthH'); p bigint; lt text; r jsonb; got jsonb := '{}';
        utc0 bigint; agg0 bigint;
begin
  pa := (d - interval '1 month')::date;
  -- whole days to yesterday, both sides (SOLAR-793): the month before to yesterday a month back (pz)
  pz := (d - 1 - interval '1 month')::date;
  if extract(day from pz) <> extract(day from d - 1) or extract(day from d) = 1 then
    perform pg_temp.ok('D4 SOLAR-708 (skipped: no such day a month back, or the month''s first day)', true);
    return;
  end if;
  ps := date_trunc('month', pz)::date; cs := date_trunc('month', d)::date;
  a_lo := public.day_start_epoch_tz(pa, zn);
  utc0 := extract(epoch from pa::timestamp)::bigint;          -- 00:00 UTC on the matching day
  agg0 := a_lo + 400 * 60;                                     -- 06:40 local
  -- the matching day's UTC partitions (readings), as production had them
  for lt in select unnest(array['readings']) loop
    begin
      execute format('create table public.%I partition of public.%I for values from (%s) to (%s)',
                     lt || '_t708a', lt, utc0 - 86400, utc0);
    exception when invalid_object_definition or duplicate_table then null;
    end;
    begin
      execute format('create table public.%I partition of public.%I for values from (%s) to (%s)',
                     lt || '_t708b', lt, utc0, utc0 + 86400);
    exception when invalid_object_definition or duplicate_table then null;
    end;
  end loop;
  foreach p in array array[pm, pf, ph] loop
    perform pg_temp.inv(p, 'T' || p);
    -- finished days of both periods: day totals
    insert into public.plant_energy (plant_id, bucket, period, pv_kwh, load_kwh, imp_kwh, exp_kwh, chg_kwh, dischg_kwh, synced_at)
    select p, 'day', g::date, 10, 5, 1, 0, 0, 0, now() + interval '1 day'
      from generate_series(ps, pz, interval '1 day') g
    union all
    select p, 'day', g::date, 10, 5, 1, 0, 0, 0, now() + interval '1 day'
      from generate_series(cs, d - 1, interval '1 day') g
    on conflict do nothing;
    -- today to noon
    insert into public.agg_minute (plant_id, ts, pv_w, load_w, grid_w)
    select p, m, 1500, 500, 100 from generate_series(d0, t, 60) m;
  end loop;
  -- the matching day to noon, 1000 W solar, 500 W home, 200 W from the grid, every minute
  -- M: all minute rows
  insert into public.readings (plant_id, sn, ts, device_time, status)
  select pm, 'T' || pm, m, pg_temp.dt(m), 1 from generate_series(a_lo, a_lo + 43200, 60) m;
  insert into public.agg_minute (plant_id, ts, pv_w, load_w, grid_w)
  select pm, m, 1000, 500, 200 from generate_series(a_lo, a_lo + 43200, 60) m;
  -- F: only five-minute rows
  insert into public.readings_5m (plant_id, sn, ts, n) select pf, 'T' || pf, b, 5 from generate_series(a_lo, a_lo + 43200, 300) b;
  insert into public.agg_5m (plant_id, ts, n, n_poller, pv_w_avg, load_w_avg, grid_w_avg, grid_in_w_avg)
  select pf, b, 5, 5, 1000, 500, 200, 200 from generate_series(a_lo, a_lo + 43200, 300) b;
  -- H: readings from 00:00 UTC, five-minute rows before; agg_minute from 06:40 local, five-minute rows before
  insert into public.readings (plant_id, sn, ts, device_time, status)
  select ph, 'T' || ph, m, pg_temp.dt(m), 1 from generate_series(utc0, a_lo + 43200, 60) m;
  insert into public.readings_5m (plant_id, sn, ts, n) select ph, 'T' || ph, b, 5 from generate_series(a_lo, utc0 - 300, 300) b;
  insert into public.agg_minute (plant_id, ts, pv_w, load_w, grid_w)
  select ph, m, 1000, 500, 200 from generate_series(agg0, a_lo + 43200, 60) m;
  insert into public.agg_5m (plant_id, ts, n, n_poller, pv_w_avg, load_w_avg, grid_w_avg, grid_in_w_avg)
  select ph, b, 5, 5, 1000, 500, 200, 200 from generate_series(a_lo, agg0 - 300, 300) b;

  foreach p in array array[pm, pf, ph] loop
    perform pg_temp.days(p);
    r := (pg_temp.figs(p, t)->'trends')->'month';
    got := got || jsonb_build_object(p::text, r);
  end loop;
  perform pg_temp.ok('D4 SOLAR-708 every minute kept: a month figure', not coalesce((got->(pm::text)->>'none')::boolean, false), got::text);
  perform pg_temp.ok('D4 SOLAR-708 only five-minute rows (no readings that day): the same figure',
    got->(pf::text) = got->(pm::text), got::text);
  perform pg_temp.ok('D4 SOLAR-708 readings from 00:00 UTC, totals from 06:40: the same figure',
    got->(ph::text) = got->(pm::text), got::text);
  perform pg_temp.ok('D4 SOLAR-708 the slice from five-minute rows sums like the minutes',
    abs((select pv from plants.slice_energy(pf, a_lo, a_lo + 43200)) - (select pv from plants.slice_energy(pm, a_lo, a_lo + 43200))) < 0.001);
  -- under 90% of the matching day in five-minute rows: the month still compares its whole days (SOLAR-793)
  delete from public.readings_5m where plant_id = pf and ts >= a_lo + 21600;
  perform pg_temp.ok('D4 SOLAR-793 a thin matching day: the same whole-days month figure',
    (pg_temp.figs(pf, t)->'trends')->'month' = got->(pm::text), ((pg_temp.figs(pf, t)->'trends')->'month')::text);
end $$;

-- ---------------------------------------------------------------------------------------------
-- D4, SOLAR-708: the year trend's matching day a year back has only five-minute rows (minutes keep
-- 31 days; five-minute rows keep for good). The year figure is the same as with every minute kept:
-- since SOLAR-793 both are whole finished days.
-- ---------------------------------------------------------------------------------------------
do $$
declare t bigint := pg_temp.noon(); d0 bigint := (select tz.d0 from tz); zn text := (select tz.z from tz);
        d date := public.today_tz((select tz.z from tz)); pa date; pz date; ps date; cs date; a_lo bigint;
        pm bigint := pg_temp.plant('990708011', 'YearM'); pf bigint := pg_temp.plant('990708012', 'YearF');
        p bigint; ym jsonb; yf jsonb; lt text; u0 bigint;
begin
  pa := (d - interval '1 year')::date;
  pz := (d - 1 - interval '1 year')::date;  -- whole days to yesterday a year back (SOLAR-793)
  if extract(day from pz) <> extract(day from d - 1) or (extract(day from d) = 1 and extract(month from d) = 1) then
    perform pg_temp.ok('D4 SOLAR-708 year (skipped: no such day a year back, or 1 Jan)', true);
    return;
  end if;
  ps := date_trunc('year', pz)::date; cs := date_trunc('year', d)::date;
  a_lo := public.day_start_epoch_tz(pa, zn);
  u0 := extract(epoch from pa::timestamp)::bigint;
  -- the year-back day's UTC partitions, for the plant that keeps every minute (as no real plant can)
  foreach lt in array array['_t708y1', '_t708y2'] loop
    begin
      execute format('create table public.%I partition of public.readings for values from (%s) to (%s)',
                     'readings' || lt, case when lt = '_t708y1' then u0 - 86400 else u0 end, case when lt = '_t708y1' then u0 else u0 + 86400 end);
    exception when invalid_object_definition or duplicate_table then null;
    end;
  end loop;
  foreach p in array array[pm, pf] loop
    perform pg_temp.inv(p, 'T' || p);
    insert into public.plant_energy (plant_id, bucket, period, pv_kwh, load_kwh, imp_kwh, exp_kwh, chg_kwh, dischg_kwh, synced_at)
    select p, 'day', g::date, 10, 5, 1, 0, 0, 0, now() + interval '1 day'
      from generate_series(ps, pz, interval '1 day') g
    union all
    select p, 'day', g::date, 12, 5, 1, 0, 0, 0, now() + interval '1 day'
      from generate_series(cs, d - 1, interval '1 day') g
    on conflict do nothing;
    insert into public.agg_minute (plant_id, ts, pv_w, load_w, grid_w)
    select p, m, 1500, 500, 100 from generate_series(d0, t, 60) m on conflict do nothing;
  end loop;
  insert into public.readings (plant_id, sn, ts, device_time, status)
  select pm, 'T' || pm, m, pg_temp.dt(m), 1 from generate_series(a_lo, a_lo + 43200, 60) m;
  insert into public.agg_minute (plant_id, ts, pv_w, load_w, grid_w)
  select pm, m, 1000, 500, 200 from generate_series(a_lo, a_lo + 43200, 60) m;
  insert into public.readings_5m (plant_id, sn, ts, n) select pf, 'T' || pf, b, 5 from generate_series(a_lo, a_lo + 43200, 300) b;
  insert into public.agg_5m (plant_id, ts, n, n_poller, pv_w_avg, load_w_avg, grid_w_avg, grid_in_w_avg)
  select pf, b, 5, 5, 1000, 500, 200, 200 from generate_series(a_lo, a_lo + 43200, 300) b;
  perform pg_temp.days(pm); perform pg_temp.days(pf);
  ym := (pg_temp.figs(pm, t)->'trends')->'year';
  yf := (pg_temp.figs(pf, t)->'trends')->'year';
  perform pg_temp.ok('D4 SOLAR-708 year back, five-minute rows only: a year figure', not coalesce((yf->>'none')::boolean, false), yf::text);
  perform pg_temp.ok('D4 SOLAR-708 ... the same as with every minute kept', yf = ym, jsonb_build_object('minutes', ym, 'five', yf)::text);
end $$;

-- ---------------------------------------------------------------------------------------------
-- D4, SOLAR-708 review (Sol, 29 Nov): five-minute rows of a day 40 days back
-- ---------------------------------------------------------------------------------------------
do $$
declare zn text := (select tz.z from tz); lo bigint := public.day_start_epoch_tz(public.today_tz((select tz.z from tz)) - 40, (select tz.z from tz));
        pp bigint := pg_temp.plant('990708021', 'Part'); pr bigint := pg_temp.plant('990708022', 'Refill');
        pe bigint := pg_temp.plant('990708023', 'Edge'); c jsonb;
begin
  -- one of two inverters read every minute, the other none: partial rows, n_poller 0
  perform pg_temp.inv(pp, 'PA'); perform pg_temp.inv(pp, 'PB');
  insert into public.readings_5m (plant_id, sn, ts, n) select pp, 'PA', b, 5 from generate_series(lo, lo + 3300, 300) b;
  insert into public.agg_5m (plant_id, ts, n, n_poller, pv_w_avg, load_w_avg, grid_w_avg, grid_in_w_avg)
  select pp, b, 5, 0, 1000, 500, 0, 0 from generate_series(lo, lo + 3300, 300) b;
  select jsonb_object_agg(x.sn, x.n) into c from plants.slice_coverage(pp, lo, lo + 3540) x;
  perform pg_temp.ok('D4 SOLAR-708 five-minute rows: the inverter that read nothing has no minutes', (c->>'PB')::float8 = 0, c::text);
  perform pg_temp.ok('D4 SOLAR-708 ... the one that read every minute has all 60', (c->>'PA')::float8 = 60, c::text);
  -- the brand's refill of the whole plant (no inverter's own rows) still counts for every inverter
  perform pg_temp.inv(pr, 'RA'); perform pg_temp.inv(pr, 'RB');
  insert into public.agg_5m (plant_id, ts, n, n_poller, pv_w_avg, load_w_avg, grid_w_avg, grid_in_w_avg)
  select pr, b, 5, 0, 1000, 500, 0, 0 from generate_series(lo, lo + 3300, 300) b;
  select jsonb_object_agg(x.sn, x.n) into c from plants.slice_coverage(pr, lo, lo + 3540) x;
  perform pg_temp.ok('D4 SOLAR-708 five-minute refill rows count for every inverter', (c->>'RA')::float8 = 60 and (c->>'RB')::float8 = 60, c::text);
  -- the slice ends 59 s into a five-minute row: one minute of it, as the minute rows give
  perform pg_temp.inv(pe, 'EA');
  insert into public.readings_5m (plant_id, sn, ts, n) values (pe, 'EA', lo, 5);
  insert into public.agg_5m (plant_id, ts, n, n_poller, pv_w_avg, load_w_avg, grid_w_avg, grid_in_w_avg)
  values (pe, lo, 5, 5, 1200, 600, 0, 0);
  perform pg_temp.ok('D4 SOLAR-708 a slice ending at :59 counts one minute of the five-minute row',
    abs((select pv from plants.slice_energy(pe, lo, lo + 59)) - 1200 / 60000.0) < 1e-9);
  perform pg_temp.ok('D4 SOLAR-708 ... and one minute of coverage',
    (select x.n from plants.slice_coverage(pe, lo, lo + 59) x) = 1);
  -- a refill landing beside the five-minute row does not hide its other minutes
  insert into public.agg_minute (plant_id, ts, pv_w, load_w, grid_w, source) values (pe, lo + 240, 1200, 600, 0, 'invhistory');
  perform pg_temp.ok('D4 SOLAR-708 one late minute row beside a five-minute row: all five minutes',
    abs((select pv from plants.slice_energy(pe, lo, lo + 299)) - 5 * 1200 / 60000.0) < 1e-9);
end $$;

-- ---------------------------------------------------------------------------------------------
-- SOLAR-730: coverage never counts a minute twice (495944 on 31 Oct: 1,651 of 1,440 minutes,
-- the brand's refill minutes added on top of minutes the inverters had read themselves)
-- ---------------------------------------------------------------------------------------------
do $$
declare lo bigint := public.day_start_epoch_tz(public.today_tz((select tz.z from tz)) - 2, (select tz.z from tz));
        p bigint := pg_temp.plant('990730001', 'Twice'); c jsonb;
begin
  perform pg_temp.inv(p, 'TA'); perform pg_temp.inv(p, 'TB');
  -- TA read every minute of the hour, and its five-minute rows of the same minutes are kept too
  perform pg_temp.rd(p, 'TA', m, null) from generate_series(lo, lo + 3540, 60) m;
  insert into public.readings_5m (plant_id, sn, ts, n) select p, 'TA', b, 5 from generate_series(lo, lo + 3300, 300) b;
  -- TB missed the first 10 minutes
  perform pg_temp.rd(p, 'TB', m, null) from generate_series(lo + 600, lo + 3540, 60) m;
  -- the poller saw the plant in every five minutes
  insert into public.agg_5m (plant_id, ts, n, n_poller, pv_w_avg, load_w_avg, grid_w_avg, grid_in_w_avg)
  select p, b, 5, 5, 1000, 500, 0, 0 from generate_series(lo, lo + 3300, 300) b;
  -- the brand's refill of the first 20 minutes: 10 TB had, 10 it lacked
  insert into public.agg_minute (plant_id, ts, pv_w, load_w, grid_w, source)
  select p, m, 1000, 500, 0, 'invhistory' from generate_series(lo, lo + 1140, 60) m;
  select jsonb_object_agg(x.sn, x.n) into c from plants.slice_coverage(p, lo, lo + 3540) x;
  perform pg_temp.ok('SOLAR-730 minute and five-minute rows of the same minutes, plus a refill: 60 of 60, not more',
    (c->>'TA')::float8 = 60, c::text);
  perform pg_temp.ok('SOLAR-730 ... the refill fills the 10 minutes the second inverter missed, once',
    (c->>'TB')::float8 = 60, c::text);
  -- ten minutes into the hour: never more than the 10 minutes of the slice
  select jsonb_object_agg(x.sn, x.n) into c from plants.slice_coverage(p, lo, lo + 599) x;
  perform pg_temp.ok('SOLAR-730 a slice of 10 minutes counts at most 10 for each inverter',
    (c->>'TA')::float8 = 10 and (c->>'TB')::float8 = 10, c::text);
end $$;

-- SOLAR-743: coverage reads only the readings of its slice's days. 538820, 2 Dec: the refill
-- minutes' own-reading check read all 14 kept days (55,499 rows, 2.4 s a trend, 46 s a run)
-- ---------------------------------------------------------------------------------------------
do $$
declare zn text := (select tz.z from tz); d date := public.today_tz((select tz.z from tz));
        lo bigint := public.day_start_epoch_tz(d - 2, (select tz.z from tz));
        p bigint := pg_temp.plant('990742001', 'Slice'); part regclass; n0 bigint; c jsonb;
begin
  perform pg_temp.inv(p, 'SL1');
  -- a reading 5 days back, in a day's partition of its own
  perform pg_temp.rd(p, 'SL1', public.day_start_epoch_tz(d - 5, zn) + 43200, null);
  part := (select r.tableoid::regclass from public.readings r where r.plant_id = p and r.sn = 'SL1');
  -- the slice: its first half hour read, the brand's refill for the second
  perform pg_temp.rd(p, 'SL1', m, null) from generate_series(lo, lo + 1740, 60) m;
  insert into public.agg_minute (plant_id, ts, pv_w, load_w, grid_w, source)
  select p, m, 1000, 500, 0, 'invhistory' from generate_series(lo + 1800, lo + 3540, 60) m;
  -- the plan the production planner chose for a plant with many days kept
  set local enable_nestloop = off;
  n0 := pg_stat_get_xact_numscans(part);
  select jsonb_object_agg(x.sn, x.n) into c from plants.slice_coverage(p, lo, lo + 3540) x;
  reset enable_nestloop;
  perform pg_temp.ok('SOLAR-743 coverage of a slice reads no other day''s readings',
    pg_stat_get_xact_numscans(part) = n0 and part::text <> (select r.tableoid::regclass::text from public.readings r where r.plant_id = p and r.ts = lo),
    format('%s scans of %s', pg_stat_get_xact_numscans(part) - n0, part));
  perform pg_temp.ok('SOLAR-743 ... and still counts the read and the refilled minutes', (c->>'SL1')::float8 = 60, c::text);
end $$;

-- SOLAR-732: a rolled-up day credits each inverter with its own minutes and the brand's refill,
-- never with another inverter's. A reads minutes 0-1, B minutes 2-3, the brand refills minute 4.
-- Then the same, but A also read minute 4 before the refill replaced it: A has it once
do $$
declare lo bigint := public.day_start_epoch_tz(public.today_tz((select tz.z from tz)) - 40, (select tz.z from tz));
        p bigint := pg_temp.plant('990732001', 'Rolled'); q bigint := pg_temp.plant('990732002', 'Overlap');
        w bigint := pg_temp.plant('990732003', 'Missed'); c jsonb;
begin
  perform pg_temp.inv(q, 'YA'); perform pg_temp.inv(q, 'YB');
  perform pg_temp.rd(q, 'YA', m, null) from unnest(array[lo, lo + 60, lo + 240]) m;
  perform pg_temp.rd(q, 'YB', m, null) from unnest(array[lo + 120, lo + 180]) m;
  insert into public.agg_minute (plant_id, ts, pv_w, load_w, grid_w, source)
  values (q, lo, 1000, 500, 0, 'poller_partial'), (q, lo + 60, 1000, 500, 0, 'poller_partial'),
         (q, lo + 120, 1000, 500, 0, 'poller_partial'), (q, lo + 180, 1000, 500, 0, 'poller_partial'),
         (q, lo + 240, 1000, 500, 0, 'invhistory');
  perform pg_temp.inv(p, 'XA'); perform pg_temp.inv(p, 'XB');
  insert into public.agg_minute (plant_id, ts, pv_w, load_w, grid_w, source)
  values (p, lo, 1000, 500, 0, 'poller_partial'), (p, lo + 60, 1000, 500, 0, 'poller_partial'),
         (p, lo + 120, 1000, 500, 0, 'poller_partial'), (p, lo + 180, 1000, 500, 0, 'poller_partial'),
         (p, lo + 240, 1000, 500, 0, 'invhistory');
  -- a third plant whose minute readings were rolled up first (the job missed its day)
  perform pg_temp.inv(w, 'WA');
  insert into public.readings_5m (plant_id, sn, ts, n) values (w, 'WA', lo, 4);
  insert into public.agg_minute (plant_id, ts, pv_w, load_w, grid_w, source)
  values (w, lo, 1000, 500, 0, 'poller'), (w, lo + 240, 1000, 500, 0, 'invhistory');
  perform private.agg_minute_rollup(31);
  -- the minute readings rolled up a day later, as rollup_old_days does
  insert into public.readings_5m (plant_id, sn, ts, n) values (p, 'XA', lo, 2), (p, 'XB', lo, 2), (q, 'YA', lo, 3), (q, 'YB', lo, 2);
  delete from public.readings where plant_id = q;
  perform pg_temp.ok('SOLAR-732 readings rolled up before the minutes: which inverter read the refill is not kept',
    (select f.n_refill is null and f.refill_read is null from public.agg_5m f where f.plant_id = w and f.ts = lo));
  perform pg_temp.ok('SOLAR-732 the minutes are rolled up', not exists (select 1 from public.agg_minute a where a.plant_id = p)
    and exists (select 1 from public.agg_5m f where f.plant_id = p and f.ts = lo));
  select jsonb_object_agg(x.sn, x.n) into c from plants.slice_coverage(p, lo, lo + 299) x;
  perform pg_temp.ok('SOLAR-732 each inverter: its own 2 minutes and the refilled one, 3 of 5',
    (c->>'XA')::float8 = 3 and (c->>'XB')::float8 = 3, c::text);
  select jsonb_object_agg(x.sn, x.n) into c from plants.slice_coverage(q, lo, lo + 299) x;
  perform pg_temp.ok('SOLAR-732 a refilled minute the inverter had read counts once: 3 and 3, not 4 and 3',
    (c->>'YA')::float8 = 3 and (c->>'YB')::float8 = 3, c::text);
end $$;

-- ---------------------------------------------------------------------------------------------
-- SOLAR-715 (a): a day's flows worked out once on the server, as the screens work them out
-- ---------------------------------------------------------------------------------------------
do $$
declare zn text := (select tz.z from tz); t bigint := pg_temp.noon(); d0 bigint := (select tz.d0 from tz);
        d date := public.today_tz((select tz.z from tz)); y date; ylo bigint; r plants.day_energy; s jsonb; f float8[];
        p bigint := pg_temp.plant('990715001', 'Flows'); q bigint := pg_temp.plant('990715002', 'NoBatt'); run jsonb;
begin
  y := d - 3; ylo := public.day_start_epoch_tz(y, zn);
  perform pg_temp.inv(p, 'FL1');
  -- 06:00 to 18:00: 1000 W solar, 600 W home, 300 W into the battery, 100 W out to the grid
  insert into public.agg_minute (plant_id, ts, pv_w, load_w, batt_w, grid_w, source)
  select p, m, 1000, 600, 300, -100, 'poller' from generate_series(ylo + 21600, ylo + 64800 - 60, 60) m;
  -- 18:00 to 22:00: the battery runs the home (500 W), the grid tops up 100 W and charges nothing
  insert into public.agg_minute (plant_id, ts, pv_w, load_w, batt_w, grid_w, source)
  select p, m, 0, 600, -500, 100, 'poller' from generate_series(ylo + 64800, ylo + 79200 - 60, 60) m;
  f := plants.day_flows_raw(p, y);
  perform pg_temp.ok('SOLAR-715 raw flows: solar to home, battery, grid; battery and grid to home',
    abs(f[1] - 7.2) < 1e-9 and abs(f[2] - 3.6) < 1e-9 and abs(f[3] - 1.2) < 1e-9 and abs(f[4] - 2) < 1e-9
    and f[5] = 0 and abs(f[6] - 0.4) < 1e-9 and f[7] = 0, f::text);
  -- the brand's finished day row: home 9 kWh against the 9.6 the readings give
  insert into public.plant_energy (plant_id, bucket, period, pv_kwh, load_kwh, imp_kwh, exp_kwh, chg_kwh, dischg_kwh, synced_at)
  values (p, 'day', y, 12, 9, 0.4, 1.2, 3.6, 2, now() + interval '1 day');
  r := plants.day_figures(p, y);
  perform pg_temp.ok('SOLAR-715 the home''s flows come down to its 9 kWh, solar''s with them',
    abs(r.pv_home + r.batt_home + r.grid_home - 9) < 1e-6 and r.pv_home + r.pv_batt + r.pv_grid <= 12 + 1e-9, row_to_json(r)::text);
  perform pg_temp.ok('SOLAR-715 the day row: totals, final, measured, independence', r.load = 9 and r.final and r.measured
    and r.independence = round(100 * (1 - 0.4 / 9)), row_to_json(r)::text);
  -- the job writes it, and again when the brand's row is synced later
  delete from plants.day_energy where plant_id = p;
  run := plants.day_energy_run(100000);
  perform pg_temp.ok('SOLAR-715 the job writes the day', exists (select 1 from plants.day_energy e where e.plant_id = p and e.day = y and e.load = 9), run::text);
  update public.plant_energy set load_kwh = 9.5, synced_at = now() + interval '2 days' where plant_id = p and bucket = 'day' and period = y;
  perform plants.day_energy_run(100000);
  perform pg_temp.ok('SOLAR-715 a changed day row is built again', (select e.load from plants.day_energy e where e.plant_id = p and e.day = y) = 9.5);
  -- a nightly sync that only re-stamps the row builds nothing again
  update plants.day_energy set built_at = now() - interval '1 day' where plant_id = p and day = y;
  update public.plant_energy set synced_at = now() + interval '3 days' where plant_id = p and bucket = 'day' and period = y;
  perform plants.day_energy_run(100000);
  perform pg_temp.ok('SOLAR-715 a re-stamped day row is not built again',
    (select e.built_at < now() - interval '1 hour' from plants.day_energy e where e.plant_id = p and e.day = y));
  -- past the fortnight a day with no finished brand row has no totals, as the 30 days
  update public.plant_energy set synced_at = now() - interval '30 days' where plant_id = p and bucket = 'day' and period = y;
  r := plants.day_figures(p, d - 20);
  perform pg_temp.ok('SOLAR-715 an old day with no finished row has no totals', r.pv is null and not r.final, row_to_json(r)::text);
  update public.plant_energy set synced_at = now() + interval '3 days' where plant_id = p and bucket = 'day' and period = y;
  -- no battery: no battery flows, solar's goes to the home and the grid
  update public.plant_config set has_battery = false where plant_id = p;
  r := plants.day_figures(p, y);
  perform pg_temp.ok('SOLAR-715 no battery: no battery flows', r.pv_batt = 0 and r.batt_home = 0 and r.batt_grid = 0 and r.grid_batt = 0, row_to_json(r)::text);
  perform plants.day_energy_run(100000);
  perform pg_temp.ok('SOLAR-715 a changed battery setting builds the days again',
    (select not e.has_batt and e.pv_batt = 0 from plants.day_energy e where e.plant_id = p and e.day = y));
  update public.plant_config set has_battery = null where plant_id = p;
  -- flows come down to the total as shown (0.36 shows 0.4), as the screens round them
  f := plants.day_split(array[0.16, 0.24, 0, 0, 0, 0, 0]::float8[], array[0.36, null, null, null, null, null]::float8[], true, true);
  perform pg_temp.ok('SOLAR-715 a set within its shown total is not brought down', f[1] = 0.16 and f[2] = 0.24, f::text);
  f := plants.day_split(array[700, 400, 0, 0, 0, 0, 0]::float8[], array[1004, null, null, null, null, null]::float8[], true, true);
  perform pg_temp.ok('SOLAR-715 from 1,000 kWh the shown total is 0.01 MWh', abs(f[1] + f[2] - 1000) < 1e-9, f::text);
  -- today: the answer carries today's flows, within today's totals
  perform pg_temp.inv(q, 'FL2');
  insert into public.agg_minute (plant_id, ts, pv_w, load_w, batt_w, grid_w, source)
  select q, m, 800, 500, 200, -100, 'poller' from generate_series(d0 + 21600, t, 60) m;
  s := pg_temp.st(q, t);
  perform pg_temp.ok('SOLAR-715 today''s flows in the answer', (s->'figures'->'today'->'flows'->>'pvHome')::numeric > 0
    and (s->'figures'->'today'->'flows'->>'pvHome')::numeric + (s->'figures'->'today'->'flows'->>'battHome')::numeric + (s->'figures'->'today'->'flows'->>'gridHome')::numeric
        <= (s->'figures'->'today'->>'load')::numeric + 0.01
    and (s->'figures'->'today'->'flows'->>'pvBatt')::numeric <= (s->'figures'->'today'->>'chg')::numeric + 0.01, s->'figures'->>'today');
  perform pg_temp.ok('SOLAR-715 saved and independence unchanged by the shared formula',
    (s->'figures'->'today'->>'independence')::numeric = 100.0, s->'figures'->>'today');
end $$;

-- ---------------------------------------------------------------------------------------------
-- SOLAR-715 (b): every figure from one function (plants.now_figures), the past from plants.day_energy
-- ---------------------------------------------------------------------------------------------
do $$
declare zn text := (select tz.z from tz); t bigint := pg_temp.noon(); d0 bigint := (select tz.d0 from tz);
        d date := public.today_tz((select tz.z from tz)); g date; s jsonb; f jsonb; b jsonb; x record; due1 timestamptz; due2 timestamptz;
        p bigint := pg_temp.plant('990715101', 'Figs'); q bigint := pg_temp.plant('990715102', 'Figs2');
        lt date; want numeric; n int; rev text;
begin
  update public.plant_config set tariff_import = 3 where plant_id = p;
  -- the setting's own build ran at the real clock and kept today's sums up to 10 min before it: run
  -- between 11:10 and noon, the build below would add on from there and miss the minutes before
  -- (SOLAR-744). That row goes, so the build below is the plant's first
  delete from plants.now where plant = p;
  perform pg_temp.inv(p, 'FG1');
  -- 40 past days of 10 kWh solar, 8 home, 2 imported (finished brand rows), and a month row before them
  for g in select generate_series(d - 40, d - 1, interval '1 day')::date loop
    insert into plants.day_energy (plant_id, day, pv, load, imp, exp, chg, dischg, pv_home, pv_batt, pv_grid, batt_home,
                                   batt_grid, grid_home, grid_batt, measured, independence, final, has_batt, has_grid)
    values (p, g, 10, 8, 2, 1, 3, 2.5, 6, 3, 1, 2, 0, 2, 0, true, 75, true, true, true);
  end loop;
  insert into public.plant_energy (plant_id, bucket, period, pv_kwh, load_kwh, imp_kwh, exp_kwh, chg_kwh, dischg_kwh, synced_at)
  values (p, 'month', (date_trunc('month', d - 40) - interval '1 month')::date, 300, 240, 60, 0, 0, 0, now());
  -- today: 1.2 kWh solar, 0.6 home, nothing imported
  insert into public.agg_minute (plant_id, ts, pv_w, load_w, batt_w, grid_w, source)
  select p, m, 1200, 600, 0, 0, 'poller' from generate_series(t - 3600, t - 60, 60) m;
  s := pg_temp.st(p, t);
  f := s->'figures';
  select coalesce(sum(e.pv), 0) as pv, coalesce(sum(e.load), 0) as load, coalesce(sum(e.imp), 0) as imp into x
    from plants.day_energy e where e.plant_id = p and e.day >= date_trunc('week', d) and e.day < d;
  perform pg_temp.ok('SOLAR-715 week: its finished days plus today',
    (f->'week'->>'pv')::numeric = round((x.pv + 1.2)::numeric, 4) and (f->'week'->>'load')::numeric = round((x.load + 0.6)::numeric, 4), f->>'week');
  perform pg_temp.ok('SOLAR-715 week: saved and independence by the one formula',
    (f->'week'->>'saved')::numeric = plants.shown_money((plants.shown_kwh(x.load + 0.6) - plants.shown_kwh(x.imp)) * 3)
    and (f->'week'->>'independence')::numeric = round((plants.day_ratios(x.load + 0.6, x.imp, null)).independence::numeric, 4), f->>'week');
  select count(*) into n from plants.day_energy e where e.plant_id = p and e.day >= date_trunc('month', d) and e.day < d;
  perform pg_temp.ok('SOLAR-715 month: its finished days plus today', (f->'month'->>'pv')::numeric = n * 10 + 1.2, f->>'month');
  perform pg_temp.ok('SOLAR-715 month: flows summed with today''s', (f->'month'->'flows'->>'pvHome')::numeric
    = round((n * 6 + (s->'figures'->'today'->'flows'->>'pvHome')::numeric), 4), f->>'month');
  -- lifetime: the brand's month row before the first whole month of day rows, then the day rows
  lt := (date_trunc('month', d - 40) + case when extract(day from d - 40) = 1 then interval '0' else interval '1 month' end)::date;
  select count(*) into n from plants.day_energy e where e.plant_id = p and e.day >= lt and e.day < d;
  want := 300 + n * 10 + 1.2;
  -- the days before lt in a month the brand has no row for count as days
  select want + count(*) * 10 into want from plants.day_energy e where e.plant_id = p and e.day < lt;
  perform pg_temp.ok('SOLAR-715 lifetime: brand months before the day rows, then the days', (f->'lifetime'->>'pv')::numeric = want,
    format('%s want %s', f->'lifetime'->>'pv', want));
  perform pg_temp.ok('SOLAR-715 lifetime: since the first month with solar', f->>'since' = (date_trunc('month', d - 40) - interval '1 month')::date::text, f->>'since');
  perform pg_temp.ok('SOLAR-715 the 30 days: 29 before and today, today last',
    jsonb_array_length(f->'days') = 30 and f->'days'->29->>0 = d::text and (f->'days'->29->>1)::numeric = 1.2
    and f->'days'->0->>0 = (d - 29)::text, (f->'days'->29)::text);
  perform pg_temp.ok('SOLAR-795 each period carries its trend, in the one set the screens read', f->'today'->'trend' is not null and f->'week'->'trend' is not null
    and f->'trends' is null and not s ? 'trends' and not s ? 'today', f::text);
  -- a day row built again (a refill, the brand's finished row) is counted at the next build
  rev := s->>'dayRev';
  update plants.day_energy set pv = 20, built_at = clock_timestamp() where plant_id = p and day = d - 1;
  s := pg_temp.st(p, t + 60);
  perform pg_temp.ok('SOLAR-717 a rebuilt day row changes the past days'' stamp', rev ~ '^[0-9a-f]{8}$' and s->>'dayRev' <> rev,
    format('%s then %s', rev, s->>'dayRev'));
  rev := s->>'dayRev';
  perform pg_temp.ok('SOLAR-715 a changed day row reaches the figures at the next build',
    (s->'figures'->'days'->28->>1)::numeric = 20, (s->'figures'->'days'->28)::text);
  -- the base is kept between builds: worked out once a day
  b := (select base from plants.now where plant = p);
  perform pg_temp.st(p, t + 120);
  perform pg_temp.ok('SOLAR-715 the finished days are kept between builds',
    (select base->>'v' = b->>'v' and base->>'day' = d::text from plants.now where plant = p));
  perform pg_temp.ok('SOLAR-717 no rebuilt day: the stamp stays', (select answer->>'dayRev' from plants.now where plant = p) = rev);
  -- midnight: the build that turns the day counts yesterday, built from its minutes at once
  delete from plants.day_energy where plant_id = p and day = d;
  s := pg_temp.st(p, d0 + 86400 + 30);
  f := s->'figures';
  perform pg_temp.ok('SOLAR-715 midnight: the new day''s base in the same build',
    (select base->>'day' from plants.now where plant = p) = (d + 1)::text and f->'days'->28->>0 = d::text
    and abs((f->'days'->28->>1)::numeric - 1.2) < 0.0001 and f->'days'->29->>0 = (d + 1)::text, (f->'days'->28)::text);
  perform pg_temp.ok('SOLAR-715 midnight: yesterday''s row made by the build', exists (select 1 from plants.day_energy e where e.plant_id = p and e.day = d));
  perform pg_temp.ok('SOLAR-717 midnight: yesterday''s new row changes the stamp, so a kept yesterday is asked again', s->>'dayRev' <> rev);
  perform pg_temp.ok('SOLAR-715 midnight: a new day has no today yet', f->'today' = 'null' and (f->'days'->29->>1)::numeric = 0, f->>'today');
  -- the 5-minute work at each plant's own second of the 5 minutes
  perform pg_temp.st(q, t);
  due1 := (select due_at from plants.now where plant = p);
  perform pg_temp.st(p, t);
  due1 := (select due_at from plants.now where plant = p); due2 := (select due_at from plants.now where plant = q);
  perform pg_temp.ok('SOLAR-715 the 5-minute work falls on each plant''s own second',
    extract(epoch from due1)::bigint % 300 = p % 300 or extract(epoch from due2)::bigint % 300 = q % 300,
    format('%s %s / %s %s', p % 300, extract(epoch from due1)::bigint % 300, q % 300, extract(epoch from due2)::bigint % 300));
  -- a brand month row synced again (a correction) reaches year and lifetime at the next build
  want := (select (s2->'figures'->'lifetime'->>'pv')::numeric from (select pg_temp.st(p, t) as s2) z);
  update public.plant_energy set pv_kwh = 330, synced_at = clock_timestamp() where plant_id = p and bucket = 'month';
  s := pg_temp.st(p, t + 60);
  perform pg_temp.ok('SOLAR-715 a corrected brand month row reaches lifetime', (s->'figures'->'lifetime'->>'pv')::numeric = want + 30,
    format('%s want %s', s->'figures'->'lifetime'->>'pv', want + 30));
  -- a month whose day rows are not all there counts the brand's month row, when it has one
  if extract(day from d - 40) > 1 then
    insert into public.plant_energy (plant_id, bucket, period, pv_kwh, load_kwh, imp_kwh, exp_kwh, chg_kwh, dischg_kwh, synced_at)
    values (p, 'month', date_trunc('month', d - 40)::date, 999, 900, 100, 0, 0, 0, clock_timestamp());
    n := (select count(*) from plants.day_energy e where e.plant_id = p and date_trunc('month', e.day) = date_trunc('month', d - 40));
    s := pg_temp.st(p, t + 120);
    perform pg_temp.ok('SOLAR-715 a month with missing days counts the brand''s row', (s->'figures'->'lifetime'->>'pv')::numeric = want + 30 + 999 - n * 10,
      format('%s want %s', s->'figures'->'lifetime'->>'pv', want + 30 + 999 - n * 10));
  end if;
  -- a reader's save leaves stale trends to the job, due at once
  update plants.now set trends_at = pg_temp.at(t - 900) where plant = p;
  perform plants.now_save(p, pg_temp.at(t + 180), false, false);
  perform pg_temp.ok('SOLAR-715 trends left by a reader''s save are due now',
    (select due_at <= pg_temp.at(t + 181) and trends_at = pg_temp.at(t - 900) from plants.now where plant = p));
  -- a past day older than the 30: its figures from its day row, with the day's reply
  perform set_config('request.jwt.claims', json_build_object('sub', (select user_id from plants.logins where id = pg_temp.login(p)), 'role', 'authenticated')::text, true);
  set local role authenticated;
  f := public.api_day(d - 35, p);
  reset role;
  perform set_config('request.jwt.claims', '', true);
  perform pg_temp.ok('SOLAR-715 a past day''s reply carries its day row', (f->'figures'->>'pv')::numeric = 10
    and (f->'figures'->'flows'->>'pvHome')::numeric = 6, f->>'figures');
  perform pg_temp.ok('SOLAR-715 a report waits for yesterday''s row with its last uploads',
    not public.day_rows_ready(q, d - 1) or not exists (select 1 from public.agg_minute a where a.plant_id = q and a.ts >= d0 - 86400 and a.ts < d0));
  perform pg_temp.ok('SOLAR-715 a finished day row is ready', public.day_rows_ready(p, d - 2));
  -- the emails' span: the same days, the same formula
  f := public.period_figures(p, d - 7, d - 1);
  perform pg_temp.ok('SOLAR-715 the emails sum the same day rows', (f->>'made_kwh')::numeric = 80 and (f->>'import_kwh')::numeric = 14
    and (f->>'saved_rand')::numeric = 126 and (f->>'independence_pct')::numeric = 75, f::text);
  perform pg_temp.ok('SOLAR-715 the emails: independence 0 with no home use', (public.period_figures(q, d - 7, d - 1)->>'independence_pct')::numeric = 0);
  perform pg_temp.ok('SOLAR-715 the emails'' days are the day rows', (select count(*) from public.plant_days(p, d - 7, d - 1)) = 7);
end $$;
do $$
declare t bigint := pg_temp.noon(); d date := public.today_tz((select tz.z from tz)); s jsonb;
        r bigint := pg_temp.plant('990715103', 'Fresh');
begin
  -- a fresh link: no day rows yet, the brand's month row so far; the month shows the larger of it and today
  insert into public.plant_energy (plant_id, bucket, period, pv_kwh, load_kwh, imp_kwh, exp_kwh, chg_kwh, dischg_kwh, synced_at)
  values (r, 'month', date_trunc('month', d)::date, 300, 200, 50, 0, 0, 0, now());
  insert into public.agg_minute (plant_id, ts, pv_w, load_w, batt_w, grid_w, source)
  select r, m, 1200, 600, 0, 0, 'poller' from generate_series(t - 3600, t - 60, 60) m;
  s := pg_temp.st(r, t);
  perform pg_temp.ok('SOLAR-715 a fresh link''s month: the brand''s month row', (s->'figures'->'month'->>'pv')::numeric = 300
    and (s->'figures'->'year'->>'pv')::numeric >= 300 and (s->'figures'->'week'->>'pv')::numeric < 300, s->>'figures');
end $$;

-- SOLAR-753
do $$
declare t bigint := pg_temp.noon(); d0 bigint := (select tz.d0 from tz); d date := public.today_tz((select tz.z from tz)); s jsonb;
        m0 date := date_trunc('month', d)::date; p bigint := pg_temp.plant('990753001', 'Month'); q bigint := pg_temp.plant('990753002', 'Turn');
        was numeric;
begin
  -- an older month's row corrected with a stamp older than the newest month's
  insert into public.plant_energy (plant_id, bucket, period, pv_kwh, load_kwh, imp_kwh, exp_kwh, chg_kwh, dischg_kwh, synced_at)
  values (p, 'month', (m0 - interval '1 month')::date, 300, 200, 50, 0, 0, 0, pg_temp.at(t)),
         (p, 'month', (m0 - interval '2 months')::date, 300, 200, 50, 0, 0, 0, pg_temp.at(t - 90000));
  s := pg_temp.st(p, t);
  was := (s->'figures'->'lifetime'->>'pv')::numeric;
  update public.plant_energy set pv_kwh = 340, synced_at = pg_temp.at(t - 3600)
   where plant_id = p and bucket = 'month' and period = (m0 - interval '2 months')::date;
  s := pg_temp.st(p, t + 60);
  perform pg_temp.ok('SOLAR-753 an older month''s correction reaches lifetime', was = 600 and (s->'figures'->'lifetime'->>'pv')::numeric = 640,
    format('%s then %s', was, s->'figures'->'lifetime'->>'pv'));
  -- two months' rows synced again at one moment, between their two stamps
  update public.plant_energy set synced_at = pg_temp.at(t - 4000 + case when period < (m0 - interval '1 month')::date then 0 else 2 end) where plant_id = p and bucket = 'month';
  perform pg_temp.st(p, t + 120);
  update public.plant_energy set pv_kwh = pv_kwh + 5, synced_at = (select min(x.synced_at) + (max(x.synced_at) - min(x.synced_at)) / 2 from public.plant_energy x where x.plant_id = p and x.bucket = 'month')
   where plant_id = p and bucket = 'month';
  s := pg_temp.st(p, t + 180);
  perform pg_temp.ok('SOLAR-753 ... whatever the stamps add up to', (s->'figures'->'lifetime'->>'pv')::numeric = 650, s->'figures'->>'lifetime');
  -- a save begun before midnight waits for the plant's lock; the job has built the new day, with
  -- nothing read yesterday yet. The save brings yesterday's minutes and is built at the job's
  -- moment: it is the new day's build, so yesterday's row is its to make
  delete from plants.now where plant = q;
  perform plants.now_save(q, pg_temp.at(d0 + 5));                         -- the job
  perform pg_temp.am(q, m, 6000, 3000, 0) from generate_series(d0 - 3600, d0 - 60, 60) m;
  s := plants.now_save(q, pg_temp.at(d0 - 2), false, false);               -- the save begun at 23:59:58
  perform pg_temp.ok('SOLAR-753 a save begun before midnight and built after it has yesterday''s row',
    s->>'day' = d::text and (s->'figures'->'days'->0->>1)::numeric = 6, (s->'figures'->>'days'));
  if extract(isodow from d) > 1 then
    perform pg_temp.ok('SOLAR-753 ... and yesterday in the week', (s->'figures'->'week'->>'pv')::numeric = 6, s->'figures'->>'week');
  end if;
  -- built before midnight, so no new day yet: yesterday's row is left until the day turns
  delete from plants.day_energy where plant_id = q; delete from plants.now where plant = q;
  s := plants.now_save(q, pg_temp.at(d0 - 2));
  perform pg_temp.ok('SOLAR-753 a build before midnight makes no row for the day it is in',
    s->>'day' = (d - 1)::text and not exists (select 1 from plants.day_energy e where e.plant_id = q and e.day = d - 1));
end $$;

-- ---------------------------------------------------------------------------------------------
-- D5: missing readings
-- ---------------------------------------------------------------------------------------------
do $$
declare p bigint := pg_temp.plant('990705019'); t bigint := pg_temp.noon(); d0 bigint := (select d0 from tz); s jsonb; did bigint;
begin
  insert into private.gaps (plant_id, from_ts, to_ts) values (p, d0 + 3600, d0 + 7200);
  perform history.gap_queue(p, d0 + 3600, d0 + 7200, pg_temp.at(t));
  s := pg_temp.st(p, t);
  perform pg_temp.ok('D5 a refill queued: Fetching missing readings', (s->>'fetching')::boolean, s::text);
  perform pg_temp.ok('D5 the gap it fetches is marked', s->'gaps'->0->>'state' = 'fetching', s->>'gaps');
  update history.days set status = 'given_up', closed_at = now() where plant = p and status = 'queued';
  s := pg_temp.st(p, t);
  perform pg_temp.ok('D5 the refill over: no longer fetching', not (s->>'fetching')::boolean, s::text);
  perform pg_temp.ok('D5 SunSynk no longer has them: lost for good', s->'gaps'->0->>'state' = 'lost', s->>'gaps');
end $$;
-- SOLAR-735: a refill's minutes count in today's figures, however its step ends. The kept sums
-- grow only forward, so minutes banked behind them were left out until midnight (538820, 1 Dec:
-- 45.57 kWh in the rows, 43.83 shown after two "check" refills)
do $$
declare p bigint; t bigint := pg_temp.noon(); d0 bigint := (select d0 from tz); s jsonb; did bigint; c uuid;
        w text; r text; n int := 0;
begin
  foreach w in array array['check:ok', 'import:ok', 'check:throttled'] loop
    n := n + 1; r := split_part(w, ':', 2); w := split_part(w, ':', 1);
    p := pg_temp.plant('99073500' || n);
    -- 06:00-06:59 read live: 6 kWh made; 07:00 read in part (no solar yet); summed and kept
    perform pg_temp.am(p, m, 6000, 3000, 1000) from generate_series(d0 + 6 * 3600, d0 + 6 * 3600 + 3540, 60) m;
    perform pg_temp.am(p, d0 + 7 * 3600, 0, 0, 0, 0, 50, 'poller_partial');
    s := pg_temp.st(p, t);
    perform pg_temp.ok(format('SOLAR-735 %s %s: before the refill 6 kWh', w, r), (s->'figures'->'today'->>'pv')::numeric = 6, s->'figures'->>'today');
    -- the refill banks 07:00 in full and 08:00-08:29, behind the kept sums: 3.1 kWh more
    c := gen_random_uuid();
    insert into history.days (plant, day, kind, why, due_at, claim, claimed_until, version, lane)
    values (p, public.today_tz('Africa/Johannesburg'), 'minutes', w, pg_temp.at(t), c, pg_temp.at(t + 90),
            (select i.version from plants.plant_info i where i.id = p),
            (select rr.lane from billing.reading_routes(now()) rr where rr.plant = p limit 1)) returning id into did;
    perform history.bank_minutes(did, c, (select jsonb_agg(jsonb_build_object('ts', m, 'pv_w', 6000, 'load_w', 3000, 'grid_w', 1000, 'batt_w', 0))
      from (select d0 + 7 * 3600 as m union all select generate_series(d0 + 8 * 3600, d0 + 8 * 3600 + 1740, 60)) x), 'invhistory', pg_temp.at(t + 30));
    perform pg_temp.ok(format('SOLAR-735 %s: the answer counts them as they are banked', w),
      (select (o.answer->'figures'->'today'->>'pv')::numeric from plants.now o where o.plant = p) = 9.1,
      (select o.answer->'figures'->>'today' from plants.now o where o.plant = p));
    perform history.step_done('day', did, c, r, null, pg_temp.at(t + 60));
    s := pg_temp.st(p, t + 60);
    perform pg_temp.ok(format('SOLAR-735 %s refill of today, step %s: its minutes count (9.1 kWh)', w, r),
      (s->'figures'->'today'->>'pv')::numeric = 9.1, s->'figures'->>'today');
  end loop;
end $$;

-- SOLAR-737: a battery sign decision that turns the stored watts round: the next build sums today
-- again and the day job builds the day rows again. Today's charge and discharge, and the past
-- days', kept the old sign until midnight (today) or for good (the day rows)
do $$
declare p bigint := pg_temp.plant('990737001'); d0 bigint := (select d0 from tz); y bigint := d0 - 86400; t bigint := pg_temp.noon();
        d date := public.today_tz('Africa/Johannesburg'); r jsonb; s jsonb; i int;
begin
  -- stored as charging (+): 2 kWh today 00:00-00:59, 1 kWh yesterday 00:00-00:59
  perform pg_temp.am(p, m, 0, 500, 0, 2000, 50, 'poller') from generate_series(d0, d0 + 3540, 60) m;
  perform pg_temp.am(p, m, 0, 500, 0, 1000, 50, 'poller') from generate_series(y, y + 3540, 60) m;
  insert into plants.day_energy select f.* from plants.day_figures(p, d - 1) f;
  perform pg_temp.st(p, t);
  perform pg_temp.ok('SOLAR-737 before the decision: 2 kWh charged today',
    (select (o.answer->'figures'->'today'->>'chg')::numeric = 2 and (o.answer->'figures'->'today'->>'dischg')::numeric = 0 from plants.now o where o.plant = p),
    (select o.answer->'figures'->>'today' from plants.now o where o.plant = p));
  -- the poller took + as charging; the raw watts say + is discharging: negative while the charge climbs
  for i in 0 .. 89 loop
    insert into public.readings (plant_id, sn, ts, status, batt_soc, batt_power_w, batt_w, carried)
    values (p, 'B1', d0 + 3600 + i * 60, 1, 20 + i / 5, -2000, 2000, false);
  end loop;
  r := public.batt_sign_detect(p, 'charging');
  perform pg_temp.ok('SOLAR-737 the decision turns the sign', (r->>'detected') = 'discharging' and (r->'flipped'->>'agg')::int > 0, r::text);
  -- the next build, a minute on: its kept sums are of the old sign
  s := pg_temp.st(p, t + 60);
  perform pg_temp.ok('SOLAR-737 the next build sums today again: 2 kWh discharged, none charged',
    (s->'figures'->'today'->>'chg')::numeric = 0 and (s->'figures'->'today'->>'dischg')::numeric = 2, s->'figures'->>'today');
  perform plants.day_energy_run();
  perform pg_temp.ok('SOLAR-737 yesterday''s day row is built again with the new sign',
    (select e.chg = 0 and e.dischg = 1 from plants.day_energy e where e.plant_id = p and e.day = d - 1),
    (select row_to_json(e)::text from plants.day_energy e where e.plant_id = p and e.day = d - 1));
end $$;

-- ---------------------------------------------------------------------------------------------
-- Review fixes (Sol, 29 Nov)
-- ---------------------------------------------------------------------------------------------
do $$
declare p bigint := pg_temp.plant('990705021'); t bigint := pg_temp.noon(); s jsonb; i int;
begin
  -- G1: a 09:51 upload stored at 10:00 is not "now" at 10:09
  perform pg_temp.inv(p, 'F1');
  perform pg_temp.rd(p, 'F1', t, t - 540, 230);
  s := pg_temp.st(p, t + 120);
  perform pg_temp.ok('G1 the evidence''s own time, not the minute it was stored, decides Not known', s->'grid'->>'now' = 'unknown', s->>'grid');
  -- R1: one frozen device time across the half hour is not reporting, though rows keep coming
  perform pg_temp.inv(p, 'F2');
  for i in 0 .. 40 loop perform pg_temp.rd(p, 'F2', t - 2400 + i * 60, t - 2460); end loop;
  s := pg_temp.st(p, t);
  perform pg_temp.ok('R1 a device time frozen for over 30 min: not reporting', s->'inverters'->'F2'->>'state' = 'not_reporting', s->>'inverters');
end $$;
do $$
declare p bigint := pg_temp.plant('990705022'); t bigint := pg_temp.noon(); s jsonb; i int;
begin
  -- G3: every Off minute since the last build counts, not only the newest
  perform pg_temp.inv(p, 'C1');
  perform pg_temp.rd(p, 'C1', t - 600, t - 605, 230);
  perform pg_temp.st(p, t - 600);
  for i in 1 .. 9 loop perform pg_temp.rd(p, 'C1', t - 600 + i * 60, t - 605 + i * 60, 0); end loop;
  perform pg_temp.st(p, t);
  perform pg_temp.ok('G3 nine Off minutes since the last build count nine', (select grid_off_n from plants.now where plant = p) = 9);
  -- B2: a carried reading is not fresh: no time to empty from it
  update public.plant_config set battery_kwh = 10, battery_reserve_pct = 20 where plant_id = p;
  update public.readings set batt_w = -2000, batt_soc = 60, carried = true where plant_id = p and ts > t - 300;
  s := pg_temp.st(p, t);
  perform pg_temp.ok('B2 no time to empty from a carried reading', s->'battery'->'toEmpty' = 'null', s->>'battery');
end $$;
do $$
declare p bigint := pg_temp.plant('990705023'); t bigint := pg_temp.noon(); s jsonb; l uuid;
begin
  -- R3: a removed route's OK login does not hide the remaining route's refusal
  l := pg_temp.login(p);
  perform pg_temp.inv(p, 'X1');
  perform pg_temp.rd(p, 'X1', t - 3600, t - 3600);
  insert into plants.logins (id, account, user_id, brand, kind, username, status, linked_at, last_try, last_try_at, last_ok_at)
  select gen_random_uuid(), x.account, x.user_id, x.brand, 'login', 'gone-route', 'ok', now(), 'ok', pg_temp.at(t), pg_temp.at(t)
    from plants.logins x where x.id = l;
  insert into plants.login_plants (login, plant, last_seen_at, linked_at, gone_at)
  select id, p, now(), now(), now() from plants.logins where username = 'gone-route';
  update plants.logins set status = 'needs_reconnect' where id = l;
  s := pg_temp.st(p, t);
  perform pg_temp.ok('R3 a removed route''s login says nothing: Login refused', s->>'reason' = 'login_refused', s->>'reason');
  -- the owner's setting: a visitor can't change it
  perform set_config('request.jwt.claims', json_build_object('sub', gen_random_uuid(), 'role', 'authenticated')::text, true);
  begin
    update public.plant_config set has_grid = false where plant_id = p;
    perform pg_temp.ok('G3 only the owner sets Uses the grid', false);
  exception when insufficient_privilege then
    perform pg_temp.ok('G3 only the owner sets Uses the grid', true);
  end;
  perform set_config('request.jwt.claims', '', true);
end $$;

-- ---------------------------------------------------------------------------------------------
-- SOLAR-716: one live sample in the plant's answer; one grid read; a later stamp never skips a build
-- ---------------------------------------------------------------------------------------------
do $$
declare p bigint := pg_temp.plant('990716001'); t bigint := pg_temp.noon(); s jsonb; u uuid; l jsonb; k bigint;
begin
  perform pg_temp.inv(p, 'LM1'); perform pg_temp.inv(p, 'LS1');
  insert into private.meta (sn, ord, used_strings) values ('LM1', 1, '{}'), ('LS1', 2, '{}')
    on conflict (sn) do update set ord = excluded.ord;
  update public.plant_config set battery_kwh = 10, battery_reserve_pct = 20, battery_banks = 'shared' where plant_id = p;
  -- the newest minute: both inverters, each rounded before the sum
  perform pg_temp.rl(p, 'LM1', t, t - 5, 1000.4, 600.4, 100.4, -500.4, 70);
  perform pg_temp.rl(p, 'LS1', t, t - 8, 2000.4, 300.4, 0.4, -800.4, 64);
  s := pg_temp.st(p, t);
  perform pg_temp.ok('SOLAR-716 live: watts summed over the newest minute, each rounded first',
    (s->'live'->>'pv')::int = 3000 and (s->'live'->>'load')::int = 900 and (s->'live'->>'grid')::int = 100
    and (s->'live'->>'batt')::int = -1300 and (s->'live'->>'ts')::bigint = t, s->>'live');
  perform pg_temp.ok('SOLAR-716 live: a shared pack''s charge is the first inverter''s', (s->'live'->>'soc')::int = 70, s->>'live');
  perform pg_temp.ok('SOLAR-716 battery from the same sample', s->'battery'->>'dir' = 'discharging'
    and (s->'battery'->>'w')::int = -1300 and (s->'battery'->>'soc')::int = 70
    and (s->'battery'->>'toEmpty')::int = round((70 - 20) / 100.0 * 10 / 1.3 * 60)::int, s->>'battery');
  update public.plant_config set battery_banks = 'per-inverter' where plant_id = p;
  s := pg_temp.st(p, t);
  perform pg_temp.ok('SOLAR-716 live: separate packs average', (s->'live'->>'soc')::int = 67, s->>'live');
  -- under 1 W on each inverter still discharges: the direction from the watts as read (no deadband)
  perform pg_temp.rl(p, 'LM1', t, t - 5, 1000, 600, 100, -0.4, 70);
  perform pg_temp.rl(p, 'LS1', t, t - 8, 2000, 300, 0, -0.4, 64);
  s := pg_temp.st(p, t);
  perform pg_temp.ok('SOLAR-716 -0.4 W twice is discharging, shown as 0 W', s->'battery'->>'dir' = 'discharging'
    and (s->'live'->>'batt')::int = 0, s->>'battery');
  -- a slave left out of the newest minute adds nothing (SOLAR-296)
  perform pg_temp.rl(p, 'LM1', t + 60, t + 55, 1100, 650, 50, 0, 70);
  s := pg_temp.st(p, t + 60);
  perform pg_temp.ok('SOLAR-716 live: an inverter not in the newest minute adds nothing',
    (s->'live'->>'pv')::int = 1100 and (s->'live'->>'ts')::bigint = t + 60 and s->'battery'->>'dir' = 'idle', s->>'live');
  -- the same minute saved again (a second read): the build takes the replacement
  perform pg_temp.rl(p, 'LM1', t + 60, t + 58, 1200, 650, 50, 400, 71);
  s := pg_temp.st(p, t + 60);
  perform pg_temp.ok('SOLAR-716 live: the same minute saved again replaces the sample',
    (s->'live'->>'pv')::int = 1200 and s->'battery'->>'dir' = 'charging' and (s->'live'->>'soc')::int = 71, s->>'live');
  -- silent 20 min: watts kept as the last sample, the battery Not known; a new reading recovers both
  s := pg_temp.st(p, t + 60 + 1200);
  perform pg_temp.ok('SOLAR-716 silent: the last sample stays, its battery Not known',
    (s->'live'->>'ts')::bigint = t + 60 and s->'battery'->>'dir' = 'unknown' and s->'battery'->'toFull' = 'null', s->>'battery');
  perform pg_temp.rl(p, 'LM1', t + 1320, t + 1315, 900, 700, 0, -600, 69);
  perform pg_temp.rl(p, 'LS1', t + 1320, t + 1310, 800, 0, 0, -400, 69);
  s := pg_temp.st(p, t + 1320);
  perform pg_temp.ok('SOLAR-716 recovered: the new minute is the sample', (s->'live'->>'ts')::bigint = t + 1320
    and (s->'live'->>'batt')::int = -1000 and s->'battery'->>'dir' = 'discharging', s->>'live');
  -- nothing in 2 days: the last sample stays (the overview used to look further back)
  s := pg_temp.st(p, t + 3 * 86400);
  perform pg_temp.ok('SOLAR-716 nothing in 2 days: the last sample stays', (s->'live'->>'ts')::bigint = t + 1320, s->>'live');

  -- the race: the job's build, stamped later, takes the lock first and saves before the poll's
  -- reading is in; then the poll's save at its earlier transaction-start stamp. It builds again,
  -- at the later moment, with its own reading (it used to skip)
  delete from plants.now where plant = p;
  perform plants.now_save(p, pg_temp.at(t + 1390));                        -- the job
  perform pg_temp.rl(p, 'LM1', t + 1380, t + 1378, 500, 700, 200, 0, 68);  -- the poll's reading
  s := plants.now_save(p, pg_temp.at(t + 1382));                           -- the poll's save
  perform pg_temp.ok('SOLAR-716 race: a later-stamped build does not make the poll''s build skip',
    (s->'live'->>'ts')::bigint = t + 1380 and (s->'live'->>'pv')::int = 500
    and (select built_at from plants.now where plant = p) = pg_temp.at(t + 1390), s->>'live');

  -- one grid read per build (G1 and G3 together)
  perform pg_stat_clear_snapshot();
  k := coalesce((select calls from pg_stat_xact_user_functions where schemaname = 'private' and funcname = 'grid_minutes'), 0);
  perform pg_temp.st(p, t + 1440);
  perform pg_stat_clear_snapshot();
  perform pg_temp.ok('SOLAR-716 one grid read per build',
    (select calls from pg_stat_xact_user_functions where schemaname = 'private' and funcname = 'grid_minutes') - k = 1,
    (select calls from pg_stat_xact_user_functions where schemaname = 'private' and funcname = 'grid_minutes')::text);

  -- Equipment's own list: the inverters with their newest rows
  u := (select user_id from plants.logins where id = pg_temp.login(p));
  perform set_config('request.jwt.claims', json_build_object('sub', u, 'role', 'authenticated')::text, true);
  set local role authenticated;
  l := public.api_inverters(p);
  reset role;
  perform set_config('request.jwt.claims', '', true);
  perform pg_temp.ok('SOLAR-716 api_inverters lists each inverter by order', l->0->>'sn' = 'LM1' and l->1->>'sn' = 'LS1', l::text);
end $$;
do $$
declare p bigint := pg_temp.plant('990716002'); t bigint := pg_temp.noon(); s jsonb; i int;
begin
  -- an outage longer than the grid read's 20 minutes keeps its start (G3) from the last build
  perform pg_temp.inv(p, 'LO1');
  perform pg_temp.rd(p, 'LO1', t - 7200, t - 7200, 230);
  perform pg_temp.st(p, t - 7200);
  for i in 0 .. 5 loop perform pg_temp.rd(p, 'LO1', t - 6000 + i * 60, t - 6005 + i * 60, 0); end loop;
  s := pg_temp.st(p, t - 5700);
  perform pg_temp.ok('SOLAR-716 outage start found in the read', (s->'grid'->>'since')::bigint = t - 6000, s->>'grid');
  perform pg_temp.rd(p, 'LO1', t, t - 5, 0);
  s := pg_temp.st(p, t);
  perform pg_temp.ok('SOLAR-716 a long outage keeps its start', s->'grid'->>'kind' = 'outage' and (s->'grid'->>'since')::bigint = t - 6000, s->>'grid');
  update plants.now set built_at = '-infinity' where plant = p;
  s := plants.now_save(p, pg_temp.at(t), true);
  perform pg_temp.ok('SOLAR-716 a refill reads the start again', (s->'grid'->>'since')::bigint = t - 6000, s->>'grid');
  -- the brand's history fills an earlier Off minute late: the next 5-minute slot reads it back
  insert into public.inverter_history (plant_id, sn, ts, grid_fac_hz) values (p, 'LO1', t - 6600, 10);
  perform pg_temp.rd(p, 'LO1', t + 300, t + 295, 0);
  s := pg_temp.st(p, t + 300);
  perform pg_temp.ok('SOLAR-716 a late Off minute moves the start at the next slot', (s->'grid'->>'since')::bigint = t - 6600, s->>'grid');
end $$;

-- ---------------------------------------------------------------------------------------------
-- Reads are one lookup: the plant menu and the overview carry the stored answer
-- ---------------------------------------------------------------------------------------------
do $$
declare p bigint := pg_temp.plant('990705020'); u uuid; s jsonb; m jsonb;
begin
  perform pg_temp.st(p);
  u := (select user_id from plants.logins where id = pg_temp.login(p));
  perform set_config('request.jwt.claims', json_build_object('sub', u, 'role', 'authenticated')::text, true);
  set local role authenticated;
  s := public.api_overview(p);
  m := public.api_plant_states();
  reset role;
  perform pg_temp.ok('the overview carries the stored answer', s->'state'->>'status' is not null, s->>'state');
  perform pg_temp.ok('SOLAR-716 the overview sends no inverter list and no watts of its own', not (s ? 'inverters') and not (s ? 'totals'), s::text);
  perform pg_temp.ok('the plant menu carries it too', m->0->'state'->>'status' is not null, m::text);
end $$;

-- SOLAR-687: the owner's plant settings go through api_plant_settings_set; the browser has no
-- column rights on plant_config any more
do $$
declare p bigint := pg_temp.plant('990687001'); q bigint := pg_temp.plant('990687002', 'Other'); u uuid; r jsonb;
        direct text := 'ok'; other text := 'ok'; odd text := 'ok'; src text;
begin
  u := (select user_id from plants.logins where id = pg_temp.login(p));
  perform set_config('request.jwt.claims', '', true); perform set_config('request.jwt.claim.sub', '', true);
  update public.plant_config set has_grid = true, features_source = 'detected' where plant_id = p;   -- as detection does
  perform set_config('request.jwt.claims', json_build_object('sub', u, 'role', 'authenticated')::text, true);
  set local role authenticated;
  -- a tariff alone leaves the grid answer alone (a column in SET fires its triggers)
  r := public.api_plant_settings_set(p, '{"tariff_import": 3.5}');
  src := (select c.features_source from public.plant_config c where c.plant_id = p);
  r := public.api_plant_settings_set(p, '{"battery_kwh": 10.5, "has_grid": false}');
  begin update public.plant_config set tariff_import = 9 where plant_id = p;
  exception when insufficient_privilege then direct := 'refused'; end;
  begin perform public.api_plant_settings_set(q, '{"tariff_import": 1}');
  exception when insufficient_privilege then other := 'refused'; end;
  begin perform public.api_plant_settings_set(p, '{"batt_positive_means": "charging"}');
  exception when invalid_parameter_value then odd := 'refused'; end;
  reset role;
  perform set_config('request.jwt.claims', '', true);
  perform pg_temp.ok('SOLAR-687 the owner saves settings through the function and gets the row back',
    (r->>'tariff_import')::float8 = 3.5 and (r->>'battery_kwh')::float8 = 10.5 and (r->>'has_grid')::boolean = false
    and (select c.tariff_import = 3.5 and c.features_source = 'user' from public.plant_config c where c.plant_id = p), r::text);
  perform pg_temp.ok('SOLAR-687 ... a tariff alone does not mark the grid answer as the owner''s', src = 'detected', src);
  perform pg_temp.ok('SOLAR-687 ... a direct write from the browser is refused', direct = 'refused', direct);
  perform pg_temp.ok('SOLAR-687 ... another owner''s plant is refused', other = 'refused'
    and (select c.tariff_import is distinct from 1 from public.plant_config c where c.plant_id = q), other);
  perform pg_temp.ok('SOLAR-687 ... a column that is not a setting is refused', odd = 'refused', odd);
end $$;

-- ---------------------------------------------------------------------------------------------
do $$
declare bad text;
begin
  select string_agg(format('FAIL %s: %s %s', n, label, coalesce(detail, '')), E'\n' order by n) into bad from t_results where not pass;
  if bad is not null then raise exception E'%', bad; end if;
  raise notice 'all % checks passed', (select count(*) from t_results);
end $$;
rollback;
