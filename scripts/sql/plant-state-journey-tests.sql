-- SOLAR-705: the plant's one answer (plants.now), rule by rule, from reports/rework-plant-state.md:
-- G1-G4, R1-R4, B1-B2, D1-D5. LOCAL database only, at the newest migration. One transaction, rolled back:
--   psql "$DB" -v ON_ERROR_STOP=1 -f scripts/sql/plant-state-journey-tests.sql
-- Exit 0: every check passed ("all N checks passed"). A failed check raises, so psql exits 3.

begin;
set client_min_messages = notice;
set local track_functions = 'all';   -- SOLAR-716 counts the grid reads of a build

create temp table t_results (n serial, label text, pass boolean, detail text);
-- the fixtures' plant minutes (the app's own table, public.agg_minute, is gone: SOLAR-790 plan 2); a
-- trigger below makes their blocks
create temp table fix_minute (plant_id bigint not null, ts bigint not null, pv_w double precision, load_w double precision,
  batt_w double precision, grid_w double precision, soc double precision, source text, batt_calc boolean,
  primary key (plant_id, ts));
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
  for d in select generate_series(public.today_tz('Africa/Johannesburg') - 8, public.today_tz('Africa/Johannesburg') + 1, interval '1 day')::date loop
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
  insert into pg_temp.fix_minute (plant_id, ts, pv_w, load_w, batt_w, grid_w, soc, source)
  values (p, ts, pv, load, batt, grid, soc, src) on conflict do nothing $$;
-- SOLAR-790: the figures read the 5-minute blocks (plants.block_sums), while these fixtures write
-- plant minutes (pg_temp.fix_minute). Inside the test's transaction (rolled back with it), each minute
-- written, changed or removed makes its block as the plant feed's minutes do (plants.minute_blocks).
-- the fixtures' minutes as blocks stored summed (as converted history: they stand for their whole
-- minutes, not rest blocks, SOLAR-811), as plants.minute_blocks made them before
create function pg_temp.summed_blocks(p_plant bigint, p_from bigint, p_to bigint) returns integer language plpgsql as $f$
-- SOLAR-790: plant minutes the brand gives only summed (the plant feed's refill in pg_temp.fix_minute)
-- as blocks of history stored summed (sn = '') and the plant's grid (plants.plant_5m), for each
-- 5-minute block [p_from, p_to) touches that the inverters' own blocks do not all cover as fully
-- (those are plants.blocks_build's, and win). As 2b converted the old tables: covered = the minutes,
-- energy = the minutes' watts / 60, the battery stored as the minutes have it, "+ = charging"
-- (plants.block_rows reads a summed block so, whatever the sign setting). A partial plant minute
-- counts for nothing. A summed block already there is never dropped here (converted history has no
-- minutes; the builder drops one once the inverters and the grid cover it). Returns the blocks written.
declare
  a bigint := p_from - p_from % 300;
  z bigint := p_to + (300 - p_to % 300) % 300;   -- whole blocks
  n int;
begin
  if p_from is null or p_to is null or p_to <= p_from then return 0; end if;
  -- the builder's lock: each would miss the other's uncommitted blocks
  perform pg_advisory_xact_lock(hashtext('plants.blocks'), hashtext(p_plant::text));
  with m as (
    -- a minute with no power reading covers nothing (left out below)
    select x.ts - x.ts % 300 as b, least(count(*), 5) * 60 as cov,
           least(count(x.grid_w), 5) * 60 as gcov,
           sum(x.pv_w) / 60.0 as pv, sum(x.load_w) / 60.0 as load,
           sum(greatest(x.grid_w, 0)) / 60.0 as gpos, sum(greatest(-x.grid_w, 0)) / 60.0 as gneg,
           sum(greatest(x.batt_w, 0)) / 60.0 as bpos, sum(greatest(-x.batt_w, 0)) / 60.0 as bneg,
           (array_agg(x.soc order by x.ts desc) filter (where x.soc is not null))[1] as soc
      from pg_temp.fix_minute x
     where x.plant_id = p_plant and x.ts >= a and x.ts < z and x.source is distinct from 'poller_partial'
       and (x.pv_w is not null or x.load_w is not null or x.grid_w is not null or x.batt_w is not null)
     group by 1),
  -- the plant's inverters per block (the one rule)
  inv as materialized (select x.blk, x.sn from plants.block_inverters(p_plant, a, z) x),
  own as (
    -- no summed block there, every one of the plant's inverters has its own block covering as much as
    -- the plant's minutes, and the builder's grid is known as long as the minutes' grid (plants.blocks_build's rule)
    select m.b as ts from m
     where not exists (select 1 from plants.inverter_5m o where o.plant_id = p_plant and o.ts = m.b and o.sn = '')
       and (select count(*) from inv i
             where i.blk = m.b
               and exists (select 1 from plants.inverter_5m k where k.plant_id = p_plant and k.ts = m.b and k.sn = i.sn and k.covered_s >= m.cov))
           >= greatest((select count(*) from inv i where i.blk = m.b), 1)
       and (m.gcov = 0 or exists (select 1 from plants.plant_5m g where g.plant_id = p_plant and g.ts = m.b and g.covered_s >= m.gcov))),
  ins as (
    insert into plants.inverter_5m as o (plant_id, ts, sn, covered_s, live_s, pv_wh, load_wh, grid_pos_wh, grid_neg_wh,
                                         batt_pos_wh, batt_neg_wh, soc_last, voted_s, grid_off_s)
    select p_plant, m.b, '', m.cov, 0, m.pv, m.load, m.gpos, m.gneg, m.bpos, m.bneg, m.soc, 0, 0
      from m where m.b not in (select ts from own)
    on conflict (plant_id, ts, sn) do update set
      covered_s = excluded.covered_s, pv_wh = excluded.pv_wh, load_wh = excluded.load_wh, grid_pos_wh = excluded.grid_pos_wh,
      grid_neg_wh = excluded.grid_neg_wh, batt_pos_wh = excluded.batt_pos_wh, batt_neg_wh = excluded.batt_neg_wh,
      soc_last = excluded.soc_last, built_at = now()
     -- fewer minutes than the block holds (a part refill over converted history) change nothing
     where excluded.covered_s >= o.covered_s
    returning o.ts),
  pins as (
    -- the grid of the summed blocks written, for the minutes with a grid reading
    insert into plants.plant_5m as o (plant_id, ts, covered_s, bought_wh, sold_wh, voted_s, grid_off_s)
    select p_plant, m.b, m.gcov, m.gpos, m.gneg, 0, 0
      from m join ins on ins.ts = m.b where m.gcov > 0
    on conflict (plant_id, ts) do update set
      covered_s = excluded.covered_s, bought_wh = excluded.bought_wh, sold_wh = excluded.sold_wh
     where excluded.covered_s >= o.covered_s)
  select count(*) into n from ins;
  return n;
end $f$;
create function pg_temp.minute_blocks() returns trigger language plpgsql as $$
begin
  -- the plant feed's own minutes as the app makes them; any other fixture minute stored summed
  if tg_op <> 'INSERT' and old.plant_id is not null then
    if old.source = 'plantfeed' then
      -- the feed's minutes live in plants.feed_minute (SOLAR-790 plan 3b)
      delete from plants.feed_minute f where f.plant_id = old.plant_id and f.ts = old.ts;
      perform plants.minute_blocks(old.plant_id, old.ts, old.ts + 1);
    else perform pg_temp.summed_blocks(old.plant_id, old.ts, old.ts + 1); end if;
  end if;
  if tg_op <> 'DELETE' and new.plant_id is not null then
    if new.source = 'plantfeed' then
      insert into plants.feed_minute (plant_id, ts, pv_w, load_w, batt_w, grid_w, soc)
      values (new.plant_id, new.ts, new.pv_w, new.load_w, new.batt_w, new.grid_w, new.soc)
      on conflict (plant_id, ts) do update set pv_w = excluded.pv_w, load_w = excluded.load_w, batt_w = excluded.batt_w,
        grid_w = excluded.grid_w, soc = excluded.soc;
      perform plants.minute_blocks(new.plant_id, new.ts, new.ts + 1);
    else perform pg_temp.summed_blocks(new.plant_id, new.ts, new.ts + 1); end if;
  end if;
  return null;
end $$;
create trigger t_minute_blocks after insert or update or delete on pg_temp.fix_minute
  for each row execute function pg_temp.minute_blocks();
-- the fixtures write past the triggers (session_replication_role = replica): this one still runs
alter table pg_temp.fix_minute enable always trigger t_minute_blocks;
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
  perform pg_temp.ok('SOLAR-804 the grid''s voltage from the server, over 100 V', (s->'grid'->>'volt')::numeric = 230, s->>'grid');
  perform pg_temp.ok('SOLAR-804 grid on with Uses the grid off: usesGrid is the setting', not (s->'grid'->>'usesGrid')::boolean, s->>'grid');
  perform pg_temp.rd(p, 'K1', t + 120, t + 115, 0);
  s := pg_temp.st(p, t + 120);
  perform pg_temp.ok('G3 gone again: back to off-grid at once', s->'grid'->>'kind' = 'off_grid', s->>'grid');
  -- the owner's setting on: never the 24 h guess
  update public.plant_config set has_grid = true where plant_id = p;
  update plants.now set grid_off_n = 5000 where plant = p;
  s := pg_temp.st(p, t + 120);
  perform pg_temp.ok('G3 the owner''s setting wins over the 24 h guess', s->'grid'->>'kind' = 'outage', s->>'grid');
  perform pg_temp.ok('SOLAR-804 an outage: gridOff, usesGrid, no voltage', (s->'grid'->>'gridOff')::boolean and (s->'grid'->>'usesGrid')::boolean
    and s->'grid'->'volt' = 'null', s->>'grid');
end $$;
do $$
declare p bigint := pg_temp.plant('990705005'); t bigint := pg_temp.noon(); s jsonb; i int;
begin
  -- SOLAR-796: never off-grid by itself; after 24 h of known-Off minutes (gaps do not count) the
  -- owner is asked once an outage: switched off (off-grid at once) or a power cut (stays an outage)
  perform pg_temp.inv(p, 'N1');
  perform pg_temp.rd(p, 'N1', t, t - 5, 0);
  s := pg_temp.st(p, t);
  update plants.now set grid_off_n = 1438 where plant = p;
  perform pg_temp.rd(p, 'N1', t + 60, t + 55, 0);
  s := pg_temp.st(p, t + 60);
  perform pg_temp.ok('G3 under 24 h of real Off minutes: an outage, not asked', s->'grid'->>'kind' = 'outage'
    and not (s->'grid'->>'askOff')::boolean, s->>'grid');
  s := pg_temp.st(p, t + 60);
  perform pg_temp.ok('G3 a minute counts once, however often it is built', (select grid_off_n from plants.now where plant = p) = 1439);
  perform pg_temp.rd(p, 'N1', t + 120, t + 115, 0);
  s := pg_temp.st(p, t + 120);
  perform pg_temp.ok('SOLAR-796 24 h of real Off minutes: still an outage, asked', s->'grid'->>'kind' = 'outage'
    and (s->'grid'->>'askOff')::boolean and (s->'grid'->>'gridOff')::boolean, s->>'grid');
  -- a feed-in rate, export shown (its trigger builds at the real clock, so after the minutes counted above)
  update public.plant_config set tariff_export = 1, show_export = true where plant_id = p;
  update plants.now set grid_off_n = 2 * 1440 where plant = p;
  s := pg_temp.st(p, t + 120);
  perform pg_temp.ok('SOLAR-796 2 days off, no answer: still an outage', s->'grid'->>'kind' = 'outage'
    and (s->'grid'->>'exports')::boolean, s->>'grid');
  -- Power cut (or the x): not asked again this outage
  update public.plant_config set grid_ask_at = pg_temp.at(t + 120) where plant_id = p;
  s := pg_temp.st(p, t + 120);
  perform pg_temp.ok('SOLAR-796 Power cut: an outage, not asked again', s->'grid'->>'kind' = 'outage'
    and not (s->'grid'->>'askOff')::boolean, s->>'grid');
  perform pg_temp.rd(p, 'N1', t + 180, t + 175, 230);
  s := pg_temp.st(p, t + 180);
  perform pg_temp.ok('G3 back on the first minute G1 says On', s->'grid'->>'kind' = 'grid' and not (s->'grid'->>'askOff')::boolean, s->>'grid');
  -- a new outage of 24 h asks again
  perform pg_temp.rd(p, 'N1', t + 240, t + 235, 0);
  s := pg_temp.st(p, t + 240);
  update plants.now set grid_off_n = 1440 where plant = p;
  s := pg_temp.st(p, t + 240);
  perform pg_temp.ok('SOLAR-796 a new outage of 24 h: asked again', (s->'grid'->>'askOff')::boolean, s->>'grid');
  -- I switched it off: off-grid at once, no question, no export, no voltage
  update public.plant_config set has_grid = false, features_source = 'user' where plant_id = p;
  s := pg_temp.st(p, t + 240);
  perform pg_temp.ok('SOLAR-796 I switched it off: off-grid at once', s->'grid'->>'kind' = 'off_grid'
    and not (s->'grid'->>'askOff')::boolean and not (s->'grid'->>'gridOff')::boolean and not (s->'grid'->>'usesGrid')::boolean
    and not (s->'grid'->>'exports')::boolean, s->>'grid');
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
  perform pg_temp.ok('G3 on 7 days with the setting off: asked, and the days said', (s->'grid'->>'askBack')::boolean and (s->'grid'->>'askBackDays')::int = 7, s->>'grid');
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
  -- SOLAR-1009: the plant turns off-grid after the email went: no "back" on any channel (was: back still
  -- went, SOLAR-705). The stored answer may still say outage (a save can leave plants.now due): the
  -- owner's saved answer decides
  update public.plant_config set has_grid = false, features_source = 'user' where plant_id = p;
  update plants.now set answer = jsonb_set(jsonb_set(answer, '{grid,kind}', '"outage"'), '{grid,uses}', 'null')
   where plant = p;
  perform private.email_plant_apply(p, t + 360, '{"present": true}');
  perform pg_temp.ok('SOLAR-1009 off-grid after a Grid off went out: no back', pg_temp.grid_mail(p, 'grid_back') = 0);
  for i in 7 .. 9 loop perform private.email_plant_apply(p, t + i * 60, '{"present": true}'); end loop;
  perform pg_temp.ok('SOLAR-1009 more On minutes: still no back', pg_temp.grid_mail(p, 'grid_back') = 0
    and (select grid_off_key from private.plant_alert_state where plant_id = p) is null);
  -- back on the grid: a new outage is down and back as normal
  update public.plant_config set has_grid = true, features_source = 'user' where plant_id = p;
  perform pg_temp.st(p, t + 600);
  perform private.email_plant_apply(p, t + 660, '{"present": false}');
  perform private.email_plant_apply(p, t + 720, '{"present": true}');
  perform pg_temp.ok('SOLAR-1009 a grid plant again: down and back', pg_temp.grid_mail(p, 'grid_down') = 2
    and pg_temp.grid_mail(p, 'grid_back') = 1);
end $$;
do $$
declare p bigint := pg_temp.plant('990705009'); t bigint := pg_temp.noon(); r jsonb;
begin
  -- the alert step's minute uses the one rule: an undated 0 V says nothing
  perform pg_temp.inv(p, 'E3');
  perform pg_temp.rd(p, 'E3', t, null, 0);
  insert into pg_temp.fix_minute (plant_id, ts, pv_w) values (p, t, 0);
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
  -- SOLAR-806: Delayed only from 15 min quiet (plants.quiet); late under that is still Live
  perform pg_temp.ok('R2 some inverter late, under 15 min: still Live', s->>'status' = 'live', s->>'status');
  perform pg_temp.ok('R1 the answer is due again when the next one turns', (select due_at from plants.now where plant = p) <= pg_temp.at(t + 600));
  -- a 15-minute logger's hold (900 s): 16 min after its upload it is on time; not reporting only past its hold (SOLAR-790)
  update plants.inverter_holds set live_s = 900 where plant_id = p and sn = 'RS';
  s := pg_temp.st(p, t + 700);
  perform pg_temp.ok('R1 a 900 s hold, seen 940 s ago: on time, not offline at 15 min', s->'inverters'->'RS'->>'state' = 'on_time', s->>'inverters');
  update plants.logins set last_try_at = pg_temp.at(t + 1000), last_ok_at = pg_temp.at(t + 1000) where id = pg_temp.login(p);
  s := pg_temp.st(p, t + 1000);
  perform pg_temp.ok('R1 no upload for 15 min: Not reporting', s->'inverters'->'RM'->>'state' = 'not_reporting', s->>'inverters');
  -- SOLAR-806: every inverter quiet 15 min: Delayed, faded, the newest reading's time; Offline from 60
  perform pg_temp.ok('R2 no inverter reporting for 15 min: Delayed, faded', s->>'status' = 'delayed' and (s->>'faded')::boolean and s->'detail' ? 'lastAt', s::text);
  perform pg_temp.ok('R3 calls fine, readings old: inverters not uploading', s->>'reason' = 'not_uploading', s->>'reason');
  update plants.logins set last_try_at = pg_temp.at(t + 3700), last_ok_at = pg_temp.at(t + 3700) where id = pg_temp.login(p);
  s := pg_temp.st(p, t + 3700);
  perform pg_temp.ok('R2 no inverter reporting for 60 min: Offline', s->>'status' = 'offline', s->>'status');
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
  -- reconnected: until the first good reading. The reading above (an hour before noon) and its
  -- blocks go, so the check holds at any time of day (before 11:00 local it lies after the reconnect)
  delete from public.readings where plant_id = p;
  delete from plants.inverter_5m where plant_id = p;
  update plants.logins set status = 'ok', last_try = 'ok', last_ok_at = now() where id = l;
  perform pg_temp.ok('R4 just reconnected: Reconnected', plants.login_word(l) = 'reconnected');
  -- (a raw reading: SOLAR-790 plan 3b)
  insert into public.readings (plant_id, sn, ts, carried, pv_w) values (p, 'R4' || p, extract(epoch from now())::bigint / 60 * 60 + 60, false, 100);
  perform pg_temp.ok('R4 the first good reading ends Reconnected', plants.login_word(l) = 'ok');
  -- the plant gone from SunSynk. The reading just above goes again: from ~15 min before noon it is
  -- fresh at the check's noon, and a live plant has no reason
  delete from public.readings where plant_id = p;
  delete from plants.inverter_5m where plant_id = p;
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
  perform pg_temp.ok('SOLAR-848 above the reserve: not below it', s->'battery'->'belowReserve' = 'false', s->>'battery');
  -- SOLAR-848: discharging at or below the reserve: below reserve, no time to empty (never "0 min")
  perform pg_temp.rl(p, 'B1', t, t - 5, 0, 500, 0, -2000, 20);
  s := pg_temp.st(p, t);
  perform pg_temp.ok('SOLAR-848 at the reserve, discharging: below reserve, no time to empty',
    s->'battery'->'belowReserve' = 'true' and s->'battery'->'toEmpty' = 'null', s->>'battery');
  perform pg_temp.rl(p, 'B1', t, t - 5, 0, 500, 0, -150, 15);
  s := pg_temp.st(p, t);
  perform pg_temp.ok('SOLAR-848 under 200 W below the reserve: still below reserve',
    s->'battery'->'belowReserve' = 'true' and s->'battery'->'toEmpty' = 'null', s->>'battery');
  perform pg_temp.rl(p, 'B1', t, t - 5, 0, 500, 0, 1500, 15);
  s := pg_temp.st(p, t);
  perform pg_temp.ok('SOLAR-848 charging below the reserve: not below reserve', s->'battery'->'belowReserve' = 'false', s->>'battery');
  perform pg_temp.rl(p, 'B1', t, t - 5, 0, 500, 0, -2000, 60);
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
  -- SOLAR-799: 30 s before midnight, read a minute ago: the 0 the app shows from midnight comes with it
  s := pg_temp.st(p, d0 - 30);
  perform pg_temp.ok('D2 before midnight, the turn''s 0 is sent', s->'figures'->'turn'->>'waiting' = 'true' and (s->'figures'->'turn'->>'pv')::numeric = 0, s->'figures'->>'turn');
  s := pg_temp.st(p, d0 + 5);
  perform pg_temp.ok('D1 the plant''s own day', s->>'day' = public.today_tz('Africa/Johannesburg')::text, s->>'day');
  perform pg_temp.ok('D1 the next midnight is sent', (s->>'nextMidnight')::bigint = d0 + 86400, s->>'nextMidnight');
  -- SOLAR-753, SOLAR-799: a sending plant with no reading yet today reads 0, from the server
  -- SOLAR-849: independence 100% until the first import (decided 29 Nov)
  perform pg_temp.ok('D2 at midnight a sending plant''s today is 0, waiting, not yesterday''s',
    s->'figures'->'today' = '{"pv": 0, "load": 0, "imp": 0, "exp": 0, "chg": null, "dischg": null, "saved": 0, "earned": null, "independence": 100, "flows": null, "trend": null, "waiting": true, "unit": "kWh"}'::jsonb,
    s->'figures'->>'today');
  perform pg_temp.ok('D2 ... no turn while the next midnight is a day away', s->'figures'->'turn' = 'null', s->'figures'->>'turn');
  perform pg_temp.ok('D2 ... today''s 30-day bar 0, not measured', (s->'figures'->'days'->-1->>1)::numeric = 0
    and (s->'figures'->'days'->-1->>14)::int = 0, s->'figures'->'days'->>-1);
  s := pg_temp.st(p, d0 + 1200);
  perform pg_temp.ok('D2 a plant quiet for over 15 min: a dash, and no 0 at the turn', s->'figures'->'today' = 'null' and s->'figures'->'turn' = 'null', s->>'figures');
  perform pg_temp.ok('D2 the answer is due again by the plant''s own second after the next midnight', (select due_at from plants.now where plant = p) <= pg_temp.at(d0 + 86400 + plants.trend_offset(p)));
  -- SOLAR-742: a second before midnight, the day turns at the plant's own second after it, not at
  -- midnight: all plants due at 00:00 rebuilt in the one run (7.54 s for 51 plants). This plant has
  -- a reason (quiet), so it looks again each minute: that look waits for its own second too
  s := pg_temp.st(p, d0 + 86400 - 1);
  perform pg_temp.ok('SOLAR-742 the day turns at the plant''s own second after midnight',
    (select due_at from plants.now where plant = p) = pg_temp.at(d0 + 86400 + plants.trend_offset(p)),
    format('due %s, midnight + %s s', (select due_at from plants.now where plant = p), plants.trend_offset(p)));
  -- Sol r2: a look again a minute on from 23:58:05 lands at 23:59:05, which the job takes in its
  -- 00:00 run: it waits for the plant's own second too (unless its trends' slot comes first, before 23:59)
  s := pg_temp.st(p, d0 + 86400 - 115);
  i := ((d0 + 86400 - 115 - plants.trend_offset(p)) / 300) * 300 + plants.trend_offset(p) + 300;
  perform pg_temp.ok('SOLAR-742 a look again in the last minute before midnight waits for the plant''s second',
    (select due_at from plants.now where plant = p) = pg_temp.at(case when i <= d0 + 86400 - 60 then i else d0 + 86400 + plants.trend_offset(p) end),
    format('due %s, midnight + %s s', (select due_at from plants.now where plant = p), plants.trend_offset(p)));
  -- from minute 1, the minute data: 60 minutes of 6 kW made, 3 kW home, 1 kW bought
  for i in 0 .. 59 loop perform pg_temp.am(p, d0 + 6 * 3600 + i * 60, 6000, 3000, 1000); end loop;
  s := pg_temp.st(p, t);
  perform pg_temp.ok('D3 solar from the minute data', (s->'figures'->'today'->>'pv')::numeric = 6, s->'figures'->>'today');
  perform pg_temp.ok('D3 home from the minute data', (s->'figures'->'today'->>'load')::numeric = 3, s->'figures'->>'today');
  perform pg_temp.ok('D3 imported from the minute data', (s->'figures'->'today'->>'imp')::numeric = 1, s->'figures'->>'today');
  perform pg_temp.ok('D3 saved = (home - imported) x rate, no export income', (s->'figures'->'today'->>'saved')::numeric = 4, s->'figures'->>'today');
  perform pg_temp.ok('D3 independence = 1 - imported / home, to 0.1%', (s->'figures'->'today'->>'independence')::numeric = 66.7, s->'figures'->>'today');
  -- SOLAR-800: today's Where it went and the 30 days' best days come with the answer
  perform pg_temp.ok('D3 today''s Where it went, totals as the tiles', (s->'figures'->'today'->'split'->'total'->>'solar')::numeric = 6
    and (s->'figures'->'today'->'split'->'total'->>'home')::numeric = 3 and (s->'figures'->'today'->'split'->'total'->>'grid')::numeric = 1, s->'figures'->'today'->>'split');
  perform pg_temp.ok('D3 today the best solar day of the 30 once it passes them', s->'figures'->'best'->>'pv' = s->>'day', s->'figures'->>'best');
end $$;
do $$
declare p bigint := pg_temp.plant('990705017'); t bigint := pg_temp.noon(); d0 bigint := (select d0 from tz); s jsonb; i int;
begin
  perform pg_temp.am(p, d0 + 60, 0, 0, 0);
  s := pg_temp.st(p, t);
  -- SOLAR-849: Home 0.0 and nothing imported: 100% (was none)
  perform pg_temp.ok('SOLAR-849 home 0.0, nothing imported: independence 100%', (s->'figures'->'today'->>'independence')::numeric = 100, s->'figures'->>'today');
  -- an import that shows (0.1 kWh: 0.04996 sent as 0.0500) while Home still shows 0.0: none, as before
  perform pg_temp.am(p, d0 + 120, 0, 0, 2997.6);
  s := pg_temp.st(p, t);
  perform pg_temp.ok('SOLAR-849 an import with Home 0.0: no independence', s->'figures'->'today'->'independence' = 'null', s->'figures'->>'today');
  for i in 1 .. 60 loop perform pg_temp.am(p, t - 60 * i, 0, 600, 900); end loop;
  s := pg_temp.st(p, t);
  perform pg_temp.ok('D3 independence kept between 0 and 100%', (s->'figures'->'today'->>'independence')::numeric = 0, s->'figures'->>'today');
end $$;
do $$
declare p bigint := pg_temp.plant('990705799'); t bigint := pg_temp.noon(); s jsonb; i int;
begin
  -- SOLAR-799: a plant with no grid imports and exports nothing today, so its independence is 100% (D3)
  update public.plant_config set has_grid = false, features_source = 'user', tariff_import = 2 where plant_id = p;
  for i in 1 .. 60 loop perform pg_temp.am(p, t - 60 * i, 600, 600, 300); end loop;
  s := pg_temp.st(p, t);
  perform pg_temp.ok('D3 no grid: today imports 0, independence 100%', s->'grid'->>'kind' = 'off_grid'
    and (s->'figures'->'today'->>'imp')::numeric = 0 and (s->'figures'->'today'->>'exp')::numeric = 0
    and (s->'figures'->'today'->>'independence')::numeric = 100 and (s->'figures'->'today'->>'saved')::numeric = (select r.saved from plants.day_ratios(0.6, 0, 2) r)::numeric, s->'figures'->>'today');
  -- Sol: the periods keep what was read, as the finished day row will after midnight
  perform pg_temp.ok('D3 ... the week keeps today''s import as read', (s->'figures'->'week'->>'imp')::numeric >= 0.3, s->'figures'->>'week');
end $$;

-- ---------------------------------------------------------------------------------------------
-- D4: trends
-- ---------------------------------------------------------------------------------------------
do $$
declare p bigint := pg_temp.plant('990705018'); t bigint := pg_temp.noon(); d0 bigint := (select d0 from tz); y bigint; s jsonb;
begin
  y := d0 - 86400;
  perform pg_temp.inv(p, 'T1');
  -- yesterday morning: 80% of the minutes up to noon (the blocks cover 4 of each 5, SOLAR-790)
  insert into pg_temp.fix_minute (plant_id, ts, pv_w, load_w, grid_w)
  select p, m, 1000, 500, 0 from generate_series(y, y + 43200, 60) m where (m - y) / 60 % 5 <> 0;
  insert into pg_temp.fix_minute (plant_id, ts, pv_w, load_w, grid_w)
  select p, m, 1500, 500, 0 from generate_series(d0, d0 + 43200, 60) m;
  s := pg_temp.st(p, t);
  perform pg_temp.ok('D4 under 90% of yesterday''s minutes: No data for yesterday', (s->'figures'->'today'->'trend'->>'none')::boolean, s->'figures'->'today'->>'trend');
  -- the missing fifth filled: 100%
  insert into pg_temp.fix_minute (plant_id, ts, pv_w, load_w, grid_w)
  select p, m, 1000, 500, 0 from generate_series(y, y + 43200, 60) m where (m - y) / 60 % 5 = 0;
  update plants.now set trends_at = null where plant = p;
  s := pg_temp.st(p, t);
  perform pg_temp.ok('D4 today against yesterday up to the same minute, in %', (s->'figures'->'today'->'trend'->'pv'->>'pct')::numeric = 50
    and s->'figures'->'today'->'trend'->'pv'->>'as' = 'pct', s->'figures'->'today'->>'trend');
  perform pg_temp.ok('D4 Independence as % too', s->'figures'->'today'->'trend'->'independence'->>'as' = 'pct', s->'figures'->'today'->>'trend');
  -- SOLAR-810: a build between two 5-minute ticks: the badge's Today is the tile's, not the tick's
  update plants.now set trends_at = pg_temp.at(t + 3600) where plant = p;
  perform pg_temp.am(p, m, 1500, 5000, 0) from generate_series(d0 + 43260, d0 + 43800, 60) m;
  s := pg_temp.st(p, t + 600);
  perform pg_temp.ok('SOLAR-810 between ticks: badge, tile and tooltip agree on home',
    -- as shown, to 0.1 kWh (SOLAR-729)
    round((s->'figures'->'today'->>'load')::numeric, 1) - round((s->'figures'->'today'->'trend'->'load'->>'prev')::numeric, 1)
      = (s->'figures'->'today'->'trend'->'load'->>'delta')::numeric
    and round((s->'figures'->'today'->>'pv')::numeric, 1) - round((s->'figures'->'today'->'trend'->'pv'->>'prev')::numeric, 1)
      = (s->'figures'->'today'->'trend'->'pv'->>'delta')::numeric
    and (s->'figures'->'today'->'trend'->>'cut')::bigint = y + 43800, s->'figures'->>'today');
  -- 200% or more: kWh
  update pg_temp.fix_minute set pv_w = 4000 where plant_id = p and ts >= d0;
  -- today's part of a trend is the cards' today (SOLAR-715), summed again as a refill would
  update plants.now set trends_at = null, sums = null where plant = p;
  s := pg_temp.st(p, t);
  perform pg_temp.ok('D4 kWh in place of % at 200% or more', s->'figures'->'today'->'trend'->'pv'->>'as' = 'delta', s->'figures'->'today'->>'trend');
  perform pg_temp.ok('D4 sent with the figures, in the one answer', s->'figures'->'today' ? 'trend');
end $$;

-- SOLAR-729: today's ratios from the kWh as sent. Sent to 0.0001 as a day row is (SOLAR-840; was 0.01,
-- so 0.05, printed 0.1, 90%, and 0.0 and 100% after midnight): 0.049 prints 0.0, so Independence is 100%
do $$
declare p bigint := pg_temp.plant('990729002'); t bigint := pg_temp.noon(); d0 bigint := (select d0 from tz); s jsonb;
begin
  perform pg_temp.inv(p, 'R2');
  insert into pg_temp.fix_minute (plant_id, ts, pv_w, load_w, grid_w)
  select p, m, 1000, 1000, 49 from generate_series(t - 3600, t - 60, 60) m;
  s := pg_temp.st(p, t);
  perform pg_temp.ok('SOLAR-729 today''s independence from the kWh as sent', (s->'figures'->'today'->>'imp')::numeric = 0.049
    and (s->'figures'->'today'->>'load')::numeric = 1 and (s->'figures'->'today'->>'independence')::numeric = 100, s->'figures'->>'today');
end $$;

-- SOLAR-715: today's kWh never below 0, in the answer itself (was the app's periodFigs, SOLAR-714):
-- a bad sample's negative home use reads 0 on every card, and what is worked out from it too
do $$
declare p bigint := pg_temp.plant('990715009'); t bigint := pg_temp.noon(); s jsonb;
begin
  perform pg_temp.inv(p, 'N1');
  insert into pg_temp.fix_minute (plant_id, ts, pv_w, load_w, grid_w)
  select p, m, 1000, -500, 0 from generate_series(t - 3600, t - 60, 60) m;
  s := pg_temp.st(p, t);
  perform pg_temp.ok('SOLAR-715 a negative home use reads 0 in the answer', (s->'figures'->'today'->>'load')::numeric = 0
    and (s->'figures'->'today'->>'pv')::numeric = 1 and (s->'figures'->'today'->'split'->'total'->>'home')::numeric = 0, s->'figures'->>'today');
end $$;

-- SOLAR-715: a total as shown shared out (Equipment's inverter rows): the parts add up to it as shown
do $$ begin
  perform pg_temp.ok('SOLAR-715 shown_parts: 20.08 in two halves is 10.1 + 10.0', plants.shown_parts(20.08, array[1, 1]::float8[]) = array[10.1, 10]::float8[]);
  perform pg_temp.ok('SOLAR-715 shown_parts: one part is the total, weight or none', plants.shown_parts(36.14, array[0]::float8[]) = array[36.1]::float8[]);
  perform pg_temp.ok('SOLAR-715 shown_parts: before sunrise, 0 each', plants.shown_parts(0, array[0, null]::float8[]) = array[0, 0]::float8[]);
  perform pg_temp.ok('SOLAR-715 shown_parts: nothing to share by: none', plants.shown_parts(5, array[0, 0]::float8[]) is null);
  perform pg_temp.ok('SOLAR-715 shown_parts: from 10,000 kWh in 100 kWh steps', plants.shown_parts(12345, array[1, 1, 1]::float8[]) = array[4100, 4100, 4100]::float8[]);
  perform pg_temp.ok('SOLAR-715 shown_parts: below 0 reads 0', plants.shown_parts(-3, array[1, 1]::float8[]) = array[0, 0]::float8[]);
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
  insert into pg_temp.fix_minute (plant_id, ts, pv_w, load_w, grid_w)
  select p, m, 1000, 500, 0 from generate_series(y, y + 43200, 60) m;
  -- today: 150 W from the grid for 12 minutes, 0.03 kWh
  insert into pg_temp.fix_minute (plant_id, ts, pv_w, load_w, grid_w)
  select p, m, 1000, 500, case when m < d0 + 720 then 150 else 0 end from generate_series(d0, d0 + 43200, 60) m;
  s := pg_temp.st(p, t);
  perform pg_temp.ok('SOLAR-729 Imported 0.0 kWh is Independence 100%', (s->'figures'->'today'->>'imp')::numeric < 0.05
    and (s->'figures'->'today'->>'imp')::numeric > 0 and (s->'figures'->'today'->>'independence')::numeric = 100, s->'figures'->>'today');
  perform pg_temp.ok('SOLAR-729 0.0 against 0.0 kWh imported is flat', (s->'figures'->'today'->'trend'->'imp'->>'delta')::numeric = 0
    and (s->'figures'->'today'->'trend'->'imp'->>'pct')::numeric = 0, s->'figures'->'today'->>'trend');
  perform pg_temp.ok('SOLAR-729 100% against 100% is flat', (s->'figures'->'today'->'trend'->'independence'->>'pct')::numeric = 0
    and (s->'figures'->'today'->'trend'->'independence'->>'prev')::numeric = 100, s->'figures'->'today'->>'trend');
  perform pg_temp.ok('SOLAR-729 saved from the shown kWh, as printed', (plants.day_ratios(6, 0.06, 2)).saved = 11.8
    and (plants.day_ratios(20000, 0, 1)).saved = 20000 and (plants.day_ratios(10040, 0, 1)).saved = 10000);
  perform pg_temp.ok('SOLAR-729 independence to 0.1% (SOLAR-794)', (plants.day_ratios(3, 1, null)).independence = 66.7);
  -- one unit for figures side by side: MWh when any is (9,585 next to 10,700 kWh reads 9.6 next to 10.7 MWh)
  perform pg_temp.ok('SOLAR-794 one unit side by side', plants.shown_unit(array[9585, 10700, 3, null]) = 'MWh'
    and plants.shown_unit(array[9585, 812, null]) = 'kWh' and plants.shown_unit(array[9999.96]) = 'MWh');
  perform pg_temp.ok('SOLAR-729 kWh as energyParts prints it', plants.shown_kwh(0.04) = 0 and plants.shown_kwh(0.05) = 0.1
    and plants.shown_kwh(999.94) = 999.9 and plants.shown_kwh(999.96) = 1000 and plants.shown_kwh(1004.6) = 1005
    and plants.shown_kwh(9999.5) = 10000 and plants.shown_kwh(12345.6) = 12300 and plants.shown_kwh(10049.6) = 10100);
  perform pg_temp.ok('SOLAR-794 money as moneyText prints it', plants.shown_money(123.404) = 123.4 and plants.shown_money(999.996) = 1000
    and plants.shown_money(9950.4) = 9950 and plants.shown_money(9999.6) = 10000 and plants.shown_money(12345) = 12300);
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
  -- R126.82 and R174.42 on the cards (SOLAR-794: cents under R1,000)
  perform pg_temp.ok('SOLAR-754 ... its amount and earlier figure the rand shown',
    (t->'saved'->>'prev')::numeric = 126.82 and (t->'saved'->>'delta')::numeric = 47.6, t::text);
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
       or (t->'saved'->>'delta')::numeric is distinct from round(((plants.day_ratios(a, 0, r)).saved - (plants.day_ratios(b, 0, r)).saved)::numeric, 2)
       or (t->'saved'->>'kwh')::numeric is distinct from round((t->'load'->>'delta')::numeric, 1)
       or (t->'saved'->>'delta')::float8 * coalesce((t->'saved'->>'pct')::float8, 1) < 0 then
      bad := format('rand: %s to %s at %s: %s', b, a, r, t); exit;
    end if;
  end loop;
  perform pg_temp.ok('SOLAR-754 20,000 random pairs with no grid use: Home and Saved agree', bad is null, bad);

  -- grid used in both: 10.0 - 4.0 = 6.0 kWh against 8.0 - 3.0 = 5.0 kWh is 20%
  t := plants.figure_trends(array[0, 10, 4], array[0, 8, 3], 3.4);
  perform pg_temp.ok('SOLAR-754 with grid use: the % of the kWh the grid did not supply',
    t->'saved' = jsonb_build_object('as', 'pct', 'pct', 20, 'delta', 3.4, 'prev', 17, 'kwh', 1) and (t->'load'->>'pct')::numeric = 25, t::text);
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
    and t->'saved'->'pct' = 'null' and (t->'saved'->>'delta')::numeric = 20.4 and (t->'saved'->>'prev')::numeric = 0, t::text);
  perform pg_temp.ok('SOLAR-754 nothing saved in either: flat',
    plants.figure_trends(array[0, 5, 5], array[0, 8, 9], 3.4)->'saved' = '{"as":"pct","pct":0,"delta":0,"prev":0,"kwh":0}'::jsonb);
  -- zero base
  t := plants.figure_trends(array[0, 4, 0], array[0, 0, 0], 3.4);
  perform pg_temp.ok('SOLAR-754 no home use before: both an amount', t->'load'->>'as' = 'delta' and t->'saved'->>'as' = 'delta'
    and t->'saved'->'pct' = 'null' and (t->'saved'->>'delta')::numeric = 13.6 and (t->'saved'->>'prev')::numeric = 0, t::text);
  t := plants.figure_trends(array[0, 0, 0], array[0, 4, 0], 3.4);
  perform pg_temp.ok('SOLAR-754 to nothing: -100% on both', (t->'load'->>'pct')::numeric = -100 and (t->'saved'->>'pct')::numeric = -100
    and (t->'saved'->>'delta')::numeric = -13.6, t::text);
  -- the 200% switch: before SOLAR-794, 1.4 to 4.1 kWh at R 1 printed R 1 to R 4 (300%), so Saved
  -- switched when Home had not; Saved's % is the kWh's
  t := plants.figure_trends(array[0, 4.1, 0], array[0, 1.4, 0], 1);
  perform pg_temp.ok('SOLAR-754 under 200%: both a %', t->'load'->>'as' = 'pct' and t->'saved'->>'as' = 'pct'
    and t->'saved'->'pct' = t->'load'->'pct' and (t->'saved'->>'delta')::numeric = 2.7, t::text);
  t := plants.figure_trends(array[0, 4.3, 0], array[0, 1.4, 0], 1);
  perform pg_temp.ok('SOLAR-754 over 200%: both an amount, Saved''s in rand', t->'load'->>'as' = 'delta'
    and t->'saved'->>'as' = 'delta' and (t->'load'->>'delta')::numeric = 2.9 and (t->'saved'->>'delta')::numeric = 2.9, t::text);
  -- small amounts: the % is Home's; over 200% the amount in cents (SOLAR-794)
  t := plants.figure_trends(array[0, 5.3, 0], array[0, 5.2, 0], 1);
  perform pg_temp.ok('SOLAR-754 R5.20 to R5.30: Home''s %', (t->'load'->>'pct')::numeric = 1.9 and t->'saved'
    = '{"as":"pct","pct":1.9,"delta":0.1,"prev":5.2,"kwh":0.1}'::jsonb, t::text);
  t := plants.figure_trends(array[0, 0.4, 0], array[0, 0.1, 0], 1);
  perform pg_temp.ok('SOLAR-754 R0.10 to R0.40, over 200%: the amount', t->'load'->>'as' = 'delta'
    and t->'saved' = '{"as":"delta","pct":300,"delta":0.3,"prev":0.1,"kwh":0.3}'::jsonb, t::text);
  -- the same rand shown both times, from R1,000 (whole rand): Home's %, no amount (SOLAR-794)
  t := plants.figure_trends(array[0, 500.1, 0], array[0, 500, 0], 2);
  perform pg_temp.ok('SOLAR-754 R1,000 both times: Home''s %', (t->'saved'->>'delta')::numeric = 0
    and (t->'saved'->>'prev')::numeric = 1000 and t->'saved'->'pct' = t->'load'->'pct' and t->'saved'->>'as' = 'pct', t::text);
  -- no rate
  perform pg_temp.ok('SOLAR-754 no rate: no Saved trend', plants.figure_trends(array[0, 5, 0], array[0, 4, 0], null)->'saved' = 'null'
    and plants.figure_trends(array[0, 5, 0], array[0, 4, 0], 0)->'saved' = 'null');
  -- 1,000 kWh and R10,000 up: 1,230 kWh to 1,346 kWh is 9.4%; R33.0k to R36.1k (printed to R100) 9.4% too
  t := plants.figure_trends(array[0, 1345.6, 0], array[0, 1230.3, 0], 26.8);
  perform pg_temp.ok('SOLAR-754 1,000 kWh and R 10,000 up', (t->'load'->>'pct')::numeric = 9.4 and (t->'saved'->>'pct')::numeric = 9.4
    and (t->'saved'->>'prev')::numeric = 33000 and (t->'saved'->>'delta')::numeric = 3100, t::text);
  -- Independence: the change of the one-decimal % shown, to one decimal (SOLAR-794)
  perform pg_temp.ok('SOLAR-754 Independence', plants.figure_trends(array[0, 10, 4], array[0, 8, 2], 3.4)->'independence'
    = '{"as":"pct","pct":-15,"dp":1,"prev":75}'::jsonb);
  perform pg_temp.ok('SOLAR-794 Independence 70.4% from 68.0%: 2.4', plants.figure_trends(array[0, 125, 37], array[0, 100, 32], 3.4)->'independence'
    = '{"as":"pct","pct":2.4,"dp":1,"prev":68}'::jsonb);

  -- the report emails (public.period_trends) and the app (plants.now_save's answer): the same rule
  update public.plant_config set tariff_import = 3.4 where plant_id = p;
  insert into plants.day_energy (plant_id, day, pv, load, imp, exp, chg, dischg, pv_home, pv_batt, pv_grid, batt_home,
                                 batt_grid, grid_home, grid_batt, measured, independence, final, has_batt, has_grid)
  select p, x.day, 60, x.load, 0, 0, 0, 0, x.load, 0, 0, 0, 0, 0, 0, true, 100, true, true, true
    from (values (d - 20, 37.3), (d - 19, 51.3)) x(day, load);
  t := public.period_trends(p, d - 19, d - 19, d - 20, d - 20);
  perform pg_temp.ok('SOLAR-754 the emails: 37.5% on both', (t->'load'->>'pct')::numeric = 37.5 and (t->'saved'->>'pct')::numeric = 37.5
    and (t->'saved'->>'prev')::numeric = 126.82, t::text);
  perform pg_temp.inv(p, 'S754');
  insert into public.readings (plant_id, sn, ts, device_time, status)
  select p, 'S754', m, pg_temp.dt(m), 1 from generate_series((select d0 from tz) - 86400, (select d0 from tz) - 86400 + 43200, 60) m;
  insert into pg_temp.fix_minute (plant_id, ts, pv_w, load_w, grid_w)
  select p, m, 5000, 37300.0 / 12.0166667, 0 from generate_series((select d0 from tz) - 86400, (select d0 from tz) - 86400 + 43200, 60) m
  union all
  select p, m, 5000, 51300.0 / 12.0166667, 0 from generate_series((select d0 from tz), (select d0 from tz) + 43200, 60) m;
  update plants.now set trends_at = null, sums = null where plant = p;
  t := pg_temp.st(p, pg_temp.noon())->'figures'->'today'->'trend';
  perform pg_temp.ok('SOLAR-754 the app: 37.5% on both', (t->'load'->>'pct')::numeric = 37.5 and (t->'saved'->>'pct')::numeric = 37.5
    and (t->'saved'->>'prev')::numeric = 126.82, t::text);
end $$;

-- ---------------------------------------------------------------------------------------------
-- D4, SOLAR-790: today's trend's matching slice and its coverage come from the 5-minute blocks (the
-- minute and five-minute rows, the brand's refill minutes and the rollups of SOLAR-708, -730, -732
-- and -743 no longer reach the figures: every one of them ends up in a block)
-- ---------------------------------------------------------------------------------------------
do $$
declare p bigint := pg_temp.plant('990790001'); lo bigint := (select d0 from tz) - 86400; c jsonb; e record;
begin
  perform pg_temp.inv(p, 'CA'); perform pg_temp.inv(p, 'CB');
  set local session_replication_role = replica;
  -- CA: every second of the first hour, 1,200 W; CB: none; then a block of history stored summed
  insert into plants.inverter_5m (plant_id, ts, sn, covered_s, live_s, pv_wh, load_wh, voted_s, grid_off_s)
  select p, lo + b * 300, 'CA', 300, 300, 100, 50, 0, 0 from generate_series(0, 11) b
  union all select p, lo + 3600, '', 300, 300, 100, 50, 0, 0;
  insert into plants.plant_5m (plant_id, ts, covered_s, bought_wh, sold_wh, voted_s, grid_off_s)
  select p, lo + b * 300, 300, 10, 0, 0, 0 from generate_series(0, 12) b;
  set local session_replication_role = origin;
  select jsonb_object_agg(x.sn, x.n) into c from plants.slice_coverage(p, lo, lo + 3540) x;
  perform pg_temp.ok('SOLAR-790 coverage: each inverter its own blocks'' seconds, 60 and 0 minutes', (c->>'CA')::float8 = 60 and (c->>'CB')::float8 = 0, c::text);
  select jsonb_object_agg(x.sn, x.n) into c from plants.slice_coverage(p, lo + 3600, lo + 3899) x;
  perform pg_temp.ok('SOLAR-790 coverage: a block stored summed counts for every inverter', (c->>'CA')::float8 = 5 and (c->>'CB')::float8 = 5, c::text);
  select jsonb_object_agg(x.sn, x.n) into c from plants.slice_coverage(p, lo, lo + 59) x;
  perform pg_temp.ok('SOLAR-790 coverage: a slice ending at :59 counts one minute of its block', (c->>'CA')::float8 = 1, c::text);
  select * into e from plants.slice_energy(p, lo, lo + 59);
  perform pg_temp.ok('SOLAR-790 slice: one minute of its block (20 Wh solar, 2 Wh bought)', abs(e.pv - 0.02) < 1e-9 and abs(e.imp - 0.002) < 1e-9, row_to_json(e)::text);
  select * into e from plants.slice_energy(p, lo, lo + 3899);
  perform pg_temp.ok('SOLAR-790 slice: whole blocks, both kinds, 1.3 kWh solar', abs(e.pv - 1.3) < 1e-9 and abs(e.load - 0.65) < 1e-9 and abs(e.imp - 0.13) < 1e-9, row_to_json(e)::text);
  -- both inverters' own readings over the block stored summed (CA has blocks of its own nearby, so it
  -- is one of the plant's): the builder drops the summed one
  insert into public.readings (plant_id, sn, ts, device_time, status, pv_w, load_w, grid_w, batt_power_w, carried)
  select p, z.sn, m, to_char(to_timestamp(m) at time zone plants.tz(p), 'YYYY-MM-DD HH24:MI:SS'), 1, 1000, 500, 0, 0, false
    from (values ('CA'), ('CB')) z(sn) cross join generate_series(lo + 3600, lo + 3840, 60) m;
  perform plants.blocks_build(p, lo + 3600, lo + 3900);
  perform pg_temp.ok('SOLAR-790 an inverter''s own block replaces the one stored summed',
    not exists (select 1 from plants.inverter_5m k where k.plant_id = p and k.ts = lo + 3600 and k.sn = '')
    and exists (select 1 from plants.inverter_5m k where k.plant_id = p and k.ts = lo + 3600 and k.sn = 'CB' and k.covered_s > 0));
  -- the plant feed's minutes where no inverter covers: a block stored summed; where one does: none
  set local session_replication_role = replica;
  insert into pg_temp.fix_minute (plant_id, ts, pv_w, load_w, batt_w, grid_w, soc, source)
  select p, m, 600, 300, 0, -60, 50, 'plantfeed' from generate_series(lo + 7200, lo + 7440, 60) m
  union all select p, lo + 3660, 600, 300, 0, 0, 50, 'plantfeed';
  set local session_replication_role = origin;
  perform plants.minute_blocks(p, lo + 3600, lo + 7500);
  perform pg_temp.ok('SOLAR-790 the feed''s 5 minutes: 50 Wh solar, 5 Wh sold, 5 minutes',
    (select abs(k.pv_wh - 50) < 1e-3 and abs(k.grid_neg_wh - 5) < 1e-3 and k.covered_s = 300 from plants.inverter_5m k where k.plant_id = p and k.ts = lo + 7200 and k.sn = '')
    and (select abs(g.sold_wh - 5) < 1e-3 from plants.plant_5m g where g.plant_id = p and g.ts = lo + 7200));
  perform pg_temp.ok('SOLAR-790 ... and none over the inverter''s own block',
    not exists (select 1 from plants.inverter_5m k where k.plant_id = p and k.ts = lo + 3600 and k.sn = ''));
end $$;

-- SOLAR-790: the blocks keep the brand's battery sign; the plant's setting says which side is charging
-- when they are read, so a sign decision turns no stored row round. And a block behind today's kept
-- sums, built again (a refill's day, the nightly rebuild), counts at the next build
do $$
declare p bigint := pg_temp.plant('990790002'); d0 bigint := (select d0 from tz); t bigint := extract(epoch from now())::bigint;
        x record; s jsonb; pv0 numeric;
begin
  perform pg_temp.inv(p, 'SG');
  set local session_replication_role = replica;
  insert into plants.inverter_5m (plant_id, ts, sn, covered_s, live_s, pv_wh, load_wh, batt_pos_wh, batt_neg_wh, voted_s, grid_off_s)
  values (p, d0 - 86400, 'SG', 300, 300, 0, 0, 100, 20, 0, 0);
  set local session_replication_role = origin;
  update public.plant_config set batt_positive_means = 'discharging' where plant_id = p;
  select * into x from plants.block_sums(p, d0 - 86400, d0 - 86100);
  perform pg_temp.ok('SOLAR-790 + is discharging: 20 Wh in, 100 Wh out', x.chg = 20 * 60 and x.dischg = 100 * 60, row_to_json(x)::text);
  update public.plant_config set batt_positive_means = 'charging' where plant_id = p;
  select * into x from plants.block_sums(p, d0 - 86400, d0 - 86100);
  perform pg_temp.ok('SOLAR-790 ... + is charging: 100 Wh in, 20 Wh out, the block untouched', x.chg = 100 * 60 and x.dischg = 20 * 60
    and (select k.batt_pos_wh = 100 from plants.inverter_5m k where k.plant_id = p and k.ts = d0 - 86400), row_to_json(x)::text);
  if t - d0 < 2700 then
    perform pg_temp.ok('SOLAR-790 a block built again behind the kept sums (skipped: under 45 min since midnight)', true);
    return;
  end if;
  perform pg_temp.am(p, m, 1000, 500, 0) from generate_series(d0, t - 60, 60) m;
  s := pg_temp.st(p, t);
  pv0 := (s->'figures'->'today'->>'pv')::numeric;
  update plants.inverter_5m set pv_wh = pv_wh + 1000, built_at = clock_timestamp() where plant_id = p and ts = d0;
  update plants.now set built_at = now() where plant = p;   -- the fixture's blocks were built at now(), not after
  s := plants.now_save(p, now() + interval '30 seconds');
  perform pg_temp.ok('SOLAR-790 a block built again behind the kept sums counts at the next build: 1 kWh more',
    (s->'figures'->'today'->>'pv')::numeric - pv0 = 1, format('%s then %s', pv0, s->'figures'->'today'->>'pv'));
  -- a build that began a minute before the last build and committed after it read
  pv0 := (s->'figures'->'today'->>'pv')::numeric;
  update plants.inverter_5m set pv_wh = pv_wh + 1000, built_at = (select n.built_at from plants.now n where n.plant = p) - interval '1 minute'
   where plant_id = p and ts = d0;
  s := plants.now_save(p, now() + interval '60 seconds');
  perform pg_temp.ok('SOLAR-790 ... and one whose build began before the last build and committed after: 1 kWh more',
    (s->'figures'->'today'->>'pv')::numeric - pv0 = 1, format('%s then %s', pv0, s->'figures'->'today'->>'pv'));
end $$;

-- SOLAR-790: today's hole after its refill is over: lost while nothing is inside it, though the
-- reading before it holds blocks into it (and an 8-minute hole has no whole block); not lost once
-- a history sample with watts lands inside
do $$
declare p bigint := pg_temp.plant('990790004'); h bigint := (select d0 from tz) + 10 * 3600; s jsonb;
begin
  perform pg_temp.inv(p, 'LA');
  insert into public.readings (plant_id, sn, ts, device_time, status, pv_w, load_w, grid_w, batt_power_w, carried)
  select p, 'LA', m, pg_temp.dt(m), 1, 1000, 500, 0, 0, false from unnest(array[h - 60, h, h + 540, h + 600]) m;
  perform plants.blocks_build(p, h - 60, h + 601);
  insert into private.gaps (plant_id, from_ts, to_ts) values (p, h, h + 540);
  -- the feed's minute read before the hole, in the hole's first block: not inside it
  insert into plants.inverter_5m (plant_id, ts, sn, covered_s, live_s, pv_wh, load_wh, voted_s, grid_off_s) values (p, h, '', 60, 0, 10, 5, 0, 0);
  insert into history.days (plant, day, kind, why, status, due_at, closed_at)
  values (p, public.today_tz('Africa/Johannesburg'), 'minutes', 'gap', 'done', now(), now());
  s := pg_temp.st(p);
  perform pg_temp.ok('SOLAR-790 an empty 8-minute hole after its refill: lost', s->'gaps' @> jsonb_build_array(jsonb_build_object('state', 'lost')), (s->'gaps')::text);
  insert into public.inverter_history (plant_id, sn, ts, pv_w) values (p, 'LA', h + 240, 800);
  s := pg_temp.st(p);
  perform pg_temp.ok('SOLAR-790 ... with a history sample inside: not lost', s->'gaps' = '[]'::jsonb, (s->'gaps')::text);
end $$;

-- SOLAR-790: an inverter's solar for the whole block but no grid: the summed block and its grid stay
do $$
declare p bigint := pg_temp.plant('990790005'); lo bigint := (select d0 from tz) - 86400;
begin
  perform pg_temp.inv(p, 'GA');
  set local session_replication_role = replica;
  insert into plants.inverter_5m (plant_id, ts, sn, covered_s, live_s, pv_wh, load_wh, batt_pos_wh, batt_neg_wh, voted_s, grid_off_s)
  values (p, lo + 3600, '', 300, 0, 200, 100, 0, 0, 0, 0);
  insert into plants.plant_5m (plant_id, ts, covered_s, bought_wh, sold_wh, voted_s, grid_off_s) values (p, lo + 3600, 300, 10, 0, 0, 0);
  set local session_replication_role = origin;
  insert into public.readings (plant_id, sn, ts, device_time, status, pv_w, carried)
  select p, 'GA', m, pg_temp.dt(m), 1, 1000, false from generate_series(lo + 3600, lo + 3840, 60) m;
  perform plants.blocks_build(p, lo + 3600, lo + 3900);
  perform pg_temp.ok('SOLAR-790 an inverter''s solar with no grid: the summed block and its 10 Wh bought stay',
    exists (select 1 from plants.inverter_5m k where k.plant_id = p and k.ts = lo + 3600 and k.sn = '')
    and exists (select 1 from plants.plant_5m g where g.plant_id = p and g.ts = lo + 3600 and g.bought_wh = 10));
  -- a feed minute there, then the builder again: still the summed block's
  insert into pg_temp.fix_minute (plant_id, ts, pv_w, load_w, batt_w, grid_w, soc, source) values (p, lo + 3660, 600, 300, 0, 0, 50, 'plantfeed');
  perform plants.minute_blocks(p, lo + 3660, lo + 3661);
  perform plants.blocks_build(p, lo + 3600, lo + 3900);
  perform pg_temp.ok('SOLAR-790 ... after a feed minute and a rebuild too',
    exists (select 1 from plants.inverter_5m k where k.plant_id = p and k.ts = lo + 3600 and k.sn = '' and k.covered_s = 300)
    and exists (select 1 from plants.plant_5m g where g.plant_id = p and g.ts = lo + 3600 and g.bought_wh = 10));
end $$;

-- SOLAR-790: an off-grid plant (no grid in the summed block, none from the inverter): the inverter's
-- own block covering it all replaces the summed one
do $$
declare p bigint := pg_temp.plant('990790006'); lo bigint := (select d0 from tz) - 86400;
begin
  perform pg_temp.inv(p, 'OA');
  set local session_replication_role = replica;
  insert into plants.inverter_5m (plant_id, ts, sn, covered_s, live_s, pv_wh, load_wh, batt_pos_wh, batt_neg_wh, voted_s, grid_off_s)
  values (p, lo + 3600, '', 300, 0, 200, 100, 0, 0, 0, 0);
  set local session_replication_role = origin;
  insert into public.readings (plant_id, sn, ts, device_time, status, pv_w, load_w, carried)
  select p, 'OA', m, pg_temp.dt(m), 1, 1000, 500, false from generate_series(lo + 3600, lo + 3840, 60) m;
  perform plants.blocks_build(p, lo + 3600, lo + 3900);
  perform pg_temp.ok('SOLAR-790 off-grid: the inverter''s full block replaces the summed one',
    not exists (select 1 from plants.inverter_5m k where k.plant_id = p and k.ts = lo + 3600 and k.sn = ''));
end $$;

-- SOLAR-790: the plant's inverters per block (plants.block_inverters): one first reporting at 00:05
-- does not count for yesterday (a whole-day rebuild keeps yesterday's grid); one added mid-day counts
-- from its first evidence; a removed one stops 2 days after its last
do $$
declare p bigint := pg_temp.plant('990790007'); q bigint := pg_temp.plant('990790008'); lo bigint := (select d0 from tz) - 86400;
        h bigint := (select d0 from tz) - 86400 + 10 * 3600;
begin
  perform pg_temp.inv(p, 'IA'); perform pg_temp.inv(p, 'IB');
  -- the plants have history before (IA, QA): a plant with none counts its inverters from the window's start
  set local session_replication_role = replica;
  insert into plants.inverter_5m (plant_id, ts, sn, covered_s, live_s, voted_s, grid_off_s)
  values (p, lo - 300, 'IA', 300, 300, 0, 0), (q, h - 300, 'QA', 300, 300, 0, 0);
  set local session_replication_role = origin;
  insert into public.readings (plant_id, sn, ts, device_time, status, pv_w, load_w, grid_w, batt_power_w, carried)
  select p, 'IA', m, pg_temp.dt(m), 1, 1000, 500, 600, 0, false from generate_series(lo + 3600, lo + 3840, 60) m
  union all
  select p, 'IB', m, pg_temp.dt(m), 1, 1000, 500, 0, 0, false from generate_series(lo + 86400 + 300, lo + 86400 + 540, 60) m;
  perform plants.blocks_build(p, lo, lo + 86400);
  perform pg_temp.ok('SOLAR-790 an inverter first reporting at 00:05: yesterday rebuilt whole keeps its grid, 50 Wh bought',
    (select g.covered_s = 300 and abs(g.bought_wh - 50) < 0.01 from plants.plant_5m g where g.plant_id = p and g.ts = lo + 3600));
  -- q: QA all hour importing 600 W, QB from 10:30 importing 600 W
  perform pg_temp.inv(q, 'QA'); perform pg_temp.inv(q, 'QB');
  insert into public.readings (plant_id, sn, ts, device_time, status, pv_w, load_w, grid_w, batt_power_w, carried)
  select q, 'QA', m, pg_temp.dt(m), 1, 1000, 500, 600, 0, false from generate_series(h, h + 3600, 60) m
  union all
  select q, 'QB', m, pg_temp.dt(m), 1, 1000, 500, 600, 0, false from generate_series(h + 1800, h + 3600, 60) m;
  perform plants.blocks_build(q, h, h + 3601);
  perform pg_temp.ok('SOLAR-790 an inverter added mid-day: before it, the other alone is the plant (50 Wh); after, both (100 Wh)',
    (select g.covered_s = 300 and abs(g.bought_wh - 50) < 0.01 from plants.plant_5m g where g.plant_id = q and g.ts = h)
    and (select g.covered_s = 300 and abs(g.bought_wh - 100) < 0.01 from plants.plant_5m g where g.plant_id = q and g.ts = h + 1800));
  -- QC's last evidence 3 days before a block: no longer one of q's; 1 day before: still one
  perform pg_temp.inv(q, 'QC');
  perform plants.spans_seen(q, 'QC', h - 4 * 86400, h - 4 * 86400);
  perform pg_temp.ok('SOLAR-790 a removed inverter counts 2 days after its last evidence, then not',
    exists (select 1 from plants.block_inverters(q, h - 3 * 86400, h - 3 * 86400 + 300) x where x.sn = 'QC')
    and not exists (select 1 from plants.block_inverters(q, h - 86400, h - 86400 + 300) x where x.sn = 'QC'));
  -- QD silent from Monday 06:00 to Thursday 12:00 (its blocks), seen by a rebuild from Monday to Friday:
  -- not one of q's on Wednesday at noon, one again from Thursday at noon
  perform pg_temp.inv(q, 'QD');
  perform plants.spans_seen(q, 'QD', h - 6 * 86400 - 4 * 3600, h - 6 * 86400 - 4 * 3600);
  perform plants.spans_seen(q, 'QD', h - 3 * 86400 + 2 * 3600, h - 3 * 86400 + 2 * 3600);
  perform pg_temp.ok('SOLAR-790 an inverter silent Monday to Thursday does not count on Wednesday when a later rebuild sees both sides',
    not exists (select 1 from plants.block_inverters(q, h - 6 * 86400, h - 2 * 86400) x where x.sn = 'QD' and x.blk = h - 4 * 86400 + 2 * 3600)
    and exists (select 1 from plants.block_inverters(q, h - 6 * 86400, h - 2 * 86400) x where x.sn = 'QD' and x.blk = h - 5 * 86400)
    and exists (select 1 from plants.block_inverters(q, h - 6 * 86400, h - 2 * 86400) x where x.sn = 'QD' and x.blk = h - 3 * 86400 + 2 * 3600));
  -- QE's first upload read at 10:06, dated 10:02 by its own clock: one of q's in the 10:00 block
  perform pg_temp.inv(q, 'QE');
  insert into public.readings (plant_id, sn, ts, device_time, status, pv_w, carried) values (q, 'QE', h + 360, pg_temp.dt(h + 120), 1, 500, false);
  perform pg_temp.ok('SOLAR-790 a first upload dated 10:02 by its clock, read at 10:06, counts in the 10:00 block',
    exists (select 1 from plants.block_inverters(q, h, h + 600) x where x.sn = 'QE' and x.blk = h));
end $$;

-- SOLAR-790: a new plant's import, newest day first: day D built with nothing before it. Both known
-- inverters count from D's start though RB's samples begin at 01:00, so the hour RA alone covers is
-- not the plant's: the feed's minutes stand for it
do $$
declare p bigint := pg_temp.plant('990790009'); lo bigint := (select d0 from tz) - 86400;
begin
  perform pg_temp.inv(p, 'RA'); perform pg_temp.inv(p, 'RB');
  insert into public.inverter_history (plant_id, sn, ts, pv_w, load_w, grid_w, batt_w)
  select p, 'RA', m, 1000, 500, 100, 0 from generate_series(lo, lo + 7200, 60) m
  union all select p, 'RB', m, 1000, 500, 100, 0 from generate_series(lo + 3600, lo + 7200, 60) m;
  perform plants.blocks_build(p, lo, lo + 86400);
  insert into pg_temp.fix_minute (plant_id, ts, pv_w, load_w, batt_w, grid_w, soc, source)
  select p, m, 2000, 1000, 0, 200, 50, 'plantfeed' from generate_series(lo, lo + 3540, 60) m;
  perform plants.minute_blocks(p, lo, lo + 3600);
  perform pg_temp.ok('SOLAR-790 a new plant''s import: the hour one of two inverters missed is the feed''s, 2 kW solar',
    (select abs(x.pv - 2000 * 60) < 1 from plants.block_sums(p, lo, lo + 3600) x)
    and exists (select 1 from plants.block_inverters(p, lo, lo + 86400) x where x.sn = 'RB' and x.blk = lo),
    (select row_to_json(x)::text from plants.block_sums(p, lo, lo + 3600) x));
end $$;

-- SOLAR-790: the plant's inverters are stored spans (plants.inverter_spans), written where the facts
-- arise. Sol re-check 9's three cases: each wrong on the evidence scan before
do $$
declare lo bigint := (select d0 from tz) - 86400;
        a bigint := pg_temp.plant('990790020'); b bigint := pg_temp.plant('990790021'); c bigint := pg_temp.plant('990790022');
begin
  -- 1. a nightly rebuild after the plant was silent 3 days: SA2, installed at 09:00, does not count
  -- from the window's start, so 06:00-09:00 is SA1's grid alone (50 Wh)
  perform pg_temp.inv(a, 'SA1'); perform pg_temp.inv(a, 'SA2');
  perform plants.spans_seen(a, 'SA1', lo - 4 * 86400, lo - 4 * 86400 + 3600);
  insert into public.readings (plant_id, sn, ts, device_time, status, pv_w, load_w, grid_w, batt_power_w, carried)
  select a, 'SA1', m, pg_temp.dt(m), 1, 1000, 500, 600, 0, false from generate_series(lo + 6 * 3600, lo + 12 * 3600, 60) m
  union all
  select a, 'SA2', m, pg_temp.dt(m), 1, 1000, 500, 600, 0, false from generate_series(lo + 9 * 3600, lo + 12 * 3600, 60) m;
  perform plants.blocks_build(a, lo + 6 * 3600 - 2 * 86400, lo + 12 * 3600);
  perform pg_temp.ok('SOLAR-790 spans: a rebuild after a 3-day silence counts an inverter installed at 09:00 from 09:00 only, 50 Wh at 06:00',
    (select g.covered_s = 300 and abs(g.bought_wh - 50) < 0.01 from plants.plant_5m g where g.plant_id = a and g.ts = lo + 6 * 3600)
    and (select g.covered_s = 300 and abs(g.bought_wh - 100) < 0.01 from plants.plant_5m g where g.plant_id = a and g.ts = lo + 10 * 3600));
  -- 2. a new plant's day build: SB2's first reading is today at 00:05, just after the day: yesterday
  -- is SB1's alone (its samples imported for the day)
  perform pg_temp.inv(b, 'SB1'); perform pg_temp.inv(b, 'SB2');
  insert into public.inverter_history (plant_id, sn, ts, pv_w, load_w, grid_w, batt_w)
  select b, 'SB1', m, 1000, 500, 600, 0 from generate_series(lo, lo + 86340, 60) m;
  insert into public.readings (plant_id, sn, ts, device_time, status, pv_w, load_w, grid_w, batt_power_w, carried)
  values (b, 'SB2', lo + 86400 + 300, pg_temp.dt(lo + 86400 + 300), 1, 1000, 500, 600, 0, false);
  perform plants.blocks_build(b, lo, lo + 86400);
  perform pg_temp.ok('SOLAR-790 spans: an inverter first read at 00:05 today does not count for yesterday''s import build',
    not exists (select 1 from plants.block_inverters(b, lo, lo + 86400) x where x.sn = 'SB2')
    and (select g.covered_s = 300 from plants.plant_5m g where g.plant_id = b and g.ts = lo + 3600));
  -- 3. SC2's samples banked to 11:00 but their build failed (no blocks): a build from 12:00 still
  -- counts it, so SC1 alone is not the plant's grid
  perform pg_temp.inv(c, 'SC1'); perform pg_temp.inv(c, 'SC2');
  insert into public.inverter_history (plant_id, sn, ts, pv_w, load_w, grid_w, batt_w)
  select c, 'SC2', m, 1000, 500, 600, 0 from generate_series(lo + 6 * 3600, lo + 11 * 3600 - 60, 60) m;
  insert into public.readings (plant_id, sn, ts, device_time, status, pv_w, load_w, grid_w, batt_power_w, carried)
  select c, 'SC1', m, pg_temp.dt(m), 1, 1000, 500, 600, 0, false from generate_series(lo + 6 * 3600, lo + 13 * 3600, 60) m;
  perform plants.blocks_build(c, lo + 12 * 3600, lo + 13 * 3600);
  perform pg_temp.ok('SOLAR-790 spans: an inverter whose samples were never built still counts at the next build',
    exists (select 1 from plants.block_inverters(c, lo + 12 * 3600, lo + 12 * 3600 + 300) x where x.sn = 'SC2')
    and not exists (select 1 from plants.plant_5m g where g.plant_id = c and g.ts = lo + 12 * 3600 and g.covered_s = 300));
end $$;

-- SOLAR-790, Neon re-check 10: an inverter outside the plant's (UB, back after 3 days with its old
-- upload cached) adds nothing to the plant's grid: UA's 600 W alone, 50 Wh a block
do $$
declare lo bigint := (select d0 from tz) - 86400; p bigint := pg_temp.plant('990790024');
begin
  perform pg_temp.inv(p, 'UA'); perform pg_temp.inv(p, 'UB');
  -- UB's cached upload has a dated 0 V (a vote for Off); UA has no grid volts, so only UB could vote
  insert into public.readings (plant_id, sn, ts, device_time, status, pv_w, load_w, grid_w, batt_power_w, grid_volt_v, carried)
  values (p, 'UB', lo - 2 * 86400, pg_temp.dt(lo - 2 * 86400), 1, 500, 500, 600, 0, 0, false),
         (p, 'UB', lo + 10 * 3600, pg_temp.dt(lo - 2 * 86400), 1, 500, 500, 600, 0, 0, false);
  insert into public.readings (plant_id, sn, ts, device_time, status, pv_w, load_w, grid_w, batt_power_w, carried)
  select p, 'UA', m, pg_temp.dt(m), 1, 1000, 500, 600, 0, false from generate_series(lo + 10 * 3600, lo + 10 * 3600 + 600, 60) m;
  perform plants.blocks_build(p, lo + 10 * 3600, lo + 10 * 3600 + 601);
  perform pg_temp.ok('SOLAR-812 an inverter outside the plant''s gets no block with time covered',
    not exists (select 1 from plants.inverter_5m k where k.plant_id = p and k.sn = 'UB' and k.covered_s > 0));
  perform pg_temp.ok('SOLAR-790 an inverter outside the plant''s adds nothing to its grid: 50 Wh bought',
    (select g.covered_s = 300 and abs(g.bought_wh - 50) < 0.01 from plants.plant_5m g where g.plant_id = p and g.ts = lo + 10 * 3600),
    (select row_to_json(g)::text from plants.plant_5m g where g.plant_id = p and g.ts = lo + 10 * 3600));
  perform pg_temp.ok('SOLAR-812 an inverter outside the plant''s casts no grid vote: no seconds voted or Off',
    (select g.voted_s = 0 and g.grid_off_s = 0 from plants.plant_5m g where g.plant_id = p and g.ts = lo + 10 * 3600),
    (select row_to_json(g)::text from plants.plant_5m g where g.plant_id = p and g.ts = lo + 10 * 3600));
end $$;

-- SOLAR-790: the spans' writers. Samples with power open a span from their day's start; temperatures
-- alone (a failed inverter-day) do not; a sample updated with power does. Evidence within 2 days
-- joins a span; over 2 days starts another
do $$
declare lo bigint := (select d0 from tz) - 86400; p bigint := pg_temp.plant('990790023');
begin
  perform pg_temp.inv(p, 'TA'); perform pg_temp.inv(p, 'TB');
  insert into public.inverter_history (plant_id, sn, ts, pv_w) values (p, 'TA', lo + 10 * 3600, 500);
  insert into public.inverter_history (plant_id, sn, ts, batt_c) values (p, 'TB', lo + 10 * 3600, 25);
  perform pg_temp.ok('SOLAR-790 spans: a day''s samples with power open a span from the day''s start; temperatures alone none',
    exists (select 1 from plants.inverter_spans s where s.plant_id = p and s.sn = 'TA' and s.from_ts = lo and s.last_ts = lo + 10 * 3600)
    and not exists (select 1 from plants.inverter_spans s where s.plant_id = p and s.sn = 'TB'));
  update public.inverter_history set pv_w = 300 where plant_id = p and sn = 'TB';
  perform pg_temp.ok('SOLAR-790 spans: a sample given power later opens one',
    exists (select 1 from plants.inverter_spans s where s.plant_id = p and s.sn = 'TB' and s.from_ts = lo));
  perform plants.spans_seen(p, 'TA', lo + 86400 + 600, lo + 86400 + 600);
  perform plants.spans_seen(p, 'TA', lo - 5 * 86400, lo - 5 * 86400);
  perform pg_temp.ok('SOLAR-790 spans: evidence a day later joins the span; 4 days before starts another',
    (select count(*) from plants.inverter_spans s where s.plant_id = p and s.sn = 'TA') = 2
    and exists (select 1 from plants.inverter_spans s where s.plant_id = p and s.sn = 'TA' and s.from_ts = lo and s.last_ts = lo + 86400 + 600),
    (select json_agg(s)::text from plants.inverter_spans s where s.plant_id = p));
  -- a removed inverter (TB, last sample 10:00) counts 2 days after its last evidence, then not
  -- (control's call, 5 Dec: the plant's grid shows "not measured" for those 2 days)
  perform pg_temp.ok('SOLAR-790 spans: an inverter with no evidence counts 2 days past its last, then not',
    exists (select 1 from plants.block_inverters(p, lo + 10 * 3600 + 2 * 86400 - 300, lo + 10 * 3600 + 2 * 86400) x where x.sn = 'TB')
    and not exists (select 1 from plants.block_inverters(p, lo + 10 * 3600 + 2 * 86400 + 300, lo + 10 * 3600 + 2 * 86400 + 600) x where x.sn = 'TB'));
  -- Neon re-check 10: TF's clock 2 hours behind, first read at 10:00: counts from 10:00, as the builder dates it
  perform pg_temp.inv(p, 'TF');
  insert into public.readings (plant_id, sn, ts, device_time, status, pv_w, carried)
  select p, 'TF', m, pg_temp.dt(m - 7200), 1, 500, false from generate_series(lo + 10 * 3600, lo + 10 * 3600 + 600, 60) m;
  perform pg_temp.ok('SOLAR-790 spans: a clock 2 hours behind does not count its inverter before its first read',
    exists (select 1 from plants.inverter_spans s where s.plant_id = p and s.sn = 'TF' and s.from_ts = lo + 10 * 3600));
  -- Sol re-check 10: TE added at noon (its first reading); the hourly grid votes for that day count
  -- from their own time, not the day's start
  perform pg_temp.inv(p, 'TE');
  insert into public.readings (plant_id, sn, ts, device_time, status, pv_w, carried) values (p, 'TE', lo + 12 * 3600, pg_temp.dt(lo + 12 * 3600), 1, 500, false);
  insert into public.inverter_history (plant_id, sn, ts, grid_fac_hz) values (p, 'TE', lo + 13 * 3600, 50);
  perform pg_temp.ok('SOLAR-790 spans: an inverter added at noon does not count from midnight after its grid votes are banked',
    not exists (select 1 from plants.block_inverters(p, lo, lo + 12 * 3600) x where x.sn = 'TE'));
  -- Neon re-check 9: a logger stuck on one upload time three days back, read since (every 6 hours
  -- here), is not new evidence: it does not count today
  perform pg_temp.inv(p, 'TD');
  insert into public.readings (plant_id, sn, ts, device_time, status, pv_w, carried)
  select p, 'TD', m, pg_temp.dt(lo - 2 * 86400), 1, 500, false
    from generate_series(lo - 2 * 86400, lo + 86400 + 600, 6 * 3600) g(m);
  perform pg_temp.ok('SOLAR-790 spans: a logger stuck on an upload time 3 days old does not count today',
    not exists (select 1 from plants.block_inverters(p, lo + 86400 + 600, lo + 86400 + 900) x where x.sn = 'TD'));
  -- Sol re-check 10: TG silent 3 days, then back with its last upload time cached: no new evidence
  perform pg_temp.inv(p, 'TG');
  insert into public.readings (plant_id, sn, ts, device_time, status, pv_w, carried)
  values (p, 'TG', lo - 2 * 86400, pg_temp.dt(lo - 2 * 86400), 1, 500, false);
  insert into public.readings (plant_id, sn, ts, device_time, status, pv_w, carried)
  values (p, 'TG', lo + 86400 + 600, pg_temp.dt(lo - 2 * 86400), 1, 500, false);
  perform pg_temp.ok('SOLAR-790 spans: an inverter back after 3 days with its old upload time cached does not count',
    not exists (select 1 from plants.block_inverters(p, lo + 86400 + 600, lo + 86400 + 900) x where x.sn = 'TG'));
  -- Neon re-check 9: the answer does not hang on the window: a 35-minute build sees RB-like TB as a whole day's
  perform pg_temp.ok('SOLAR-790 spans: a 35-minute window and a whole day agree on a block',
    (select array_agg(x.sn order by x.sn) from plants.block_inverters(p, lo, lo + 2100) x where x.blk = lo)
    = (select array_agg(x.sn order by x.sn) from plants.block_inverters(p, lo, lo + 86400) x where x.blk = lo));
  -- the nightly check: a block of TC's outside every span is flagged
  set local session_replication_role = replica;
  insert into plants.inverter_5m (plant_id, ts, sn, covered_s, live_s, voted_s, grid_off_s) values (p, lo + 3600, 'TC', 300, 300, 0, 0);
  set local session_replication_role = origin;
  perform plants.day_check(p, (select (to_timestamp(lo + 3600) at time zone z)::date from tz));
  perform pg_temp.ok('SOLAR-790 spans: the day check flags an inverter''s block outside its spans',
    exists (select 1 from plants.day_checks d where d.plant_id = p and d.sn = 'TC' and d.figure = 'spans' and d.ours = 1 and d.flagged)
    and not exists (select 1 from plants.day_checks d where d.plant_id = p and d.sn = 'TA' and d.figure = 'spans'));
end $$;

-- SOLAR-790: a block stored summed stands for the plant's 5 minutes until every inverter covers as
-- much: its energy and grid are the plant's, the inverters' own wait (an inverter with 2 minutes
-- does not drop the other's 5); its battery is "+ = charging" whatever the sign setting
do $$
declare p bigint := pg_temp.plant('990790003'); lo bigint := (select d0 from tz) - 86400; x record;
begin
  perform pg_temp.inv(p, 'SA'); perform pg_temp.inv(p, 'SB');
  update public.plant_config set batt_positive_means = 'discharging' where plant_id = p;
  set local session_replication_role = replica;
  insert into plants.inverter_5m (plant_id, ts, sn, covered_s, live_s, pv_wh, load_wh, batt_pos_wh, batt_neg_wh, voted_s, grid_off_s)
  values (p, lo + 3600, '', 300, 0, 200, 100, 30, 0, 0, 0);
  insert into plants.plant_5m (plant_id, ts, covered_s, bought_wh, sold_wh, voted_s, grid_off_s) values (p, lo + 3600, 300, 10, 0, 0, 0);
  set local session_replication_role = origin;
  -- SA every minute of the block, SB its last 2 minutes
  insert into public.readings (plant_id, sn, ts, device_time, status, pv_w, load_w, grid_w, batt_power_w, carried)
  select p, z.sn, m, to_char(to_timestamp(m) at time zone plants.tz(p), 'YYYY-MM-DD HH24:MI:SS'), 1, 1000, 500, 0, 0, false
    from (values ('SA', lo + 3600), ('SB', lo + 3780)) z(sn, f) cross join lateral generate_series(z.f, lo + 3840, 60) m;
  perform plants.blocks_build(p, lo + 3600, lo + 3900);
  select * into x from plants.block_sums(p, lo + 3600, lo + 3900);
  perform pg_temp.ok('SOLAR-790 one inverter with 2 minutes: the summed block stands, 200 Wh solar, its grid kept',
    x.pv = 200 * 60 and x.imp = 10 * 60
    and exists (select 1 from plants.inverter_5m k where k.plant_id = p and k.ts = lo + 3600 and k.sn = 'SB' and k.covered_s between 1 and 299),
    row_to_json(x)::text);
  perform pg_temp.ok('SOLAR-790 a summed block''s battery is + = charging under "+ is discharging": 30 Wh in', x.chg = 30 * 60 and x.dischg = 0, row_to_json(x)::text);
  -- a feed refill over it with no minutes there (converted history has none): kept
  perform plants.minute_blocks(p, lo + 3000, lo + 4200);
  perform pg_temp.ok('SOLAR-790 a summed block with no minutes under a feed refill is kept, its grid too',
    exists (select 1 from plants.inverter_5m k where k.plant_id = p and k.ts = lo + 3600 and k.sn = '')
    and exists (select 1 from plants.plant_5m g where g.plant_id = p and g.ts = lo + 3600 and g.bought_wh = 10));
  -- one feed minute comes in over it: the 5 minutes it holds stay
  insert into pg_temp.fix_minute (plant_id, ts, pv_w, load_w, batt_w, grid_w, soc, source) values (p, lo + 3660, 600, 300, 0, 0, 50, 'plantfeed');
  perform plants.minute_blocks(p, lo + 3660, lo + 3661);
  perform pg_temp.ok('SOLAR-790 ... and a part refill of one minute over it changes nothing',
    (select k.covered_s = 300 and k.pv_wh = 200 from plants.inverter_5m k where k.plant_id = p and k.ts = lo + 3600 and k.sn = '')
    and exists (select 1 from plants.plant_5m g where g.plant_id = p and g.ts = lo + 3600 and g.bought_wh = 10));
  update public.plant_config set batt_positive_means = 'charging' where plant_id = p;
  select * into x from plants.block_sums(p, lo + 3600, lo + 3900);
  perform pg_temp.ok('SOLAR-790 ... and under "+ is charging": 30 Wh in', x.chg = 30 * 60 and x.dischg = 0, row_to_json(x)::text);
  -- SB's first 3 minutes come in: both cover the block, the summed one goes, the grid is the inverters'
  insert into public.readings (plant_id, sn, ts, device_time, status, pv_w, load_w, grid_w, batt_power_w, carried)
  select p, 'SB', m, to_char(to_timestamp(m) at time zone plants.tz(p), 'YYYY-MM-DD HH24:MI:SS'), 1, 1000, 500, 0, 0, false
    from generate_series(lo + 3600, lo + 3720, 60) m;
  perform plants.blocks_build(p, lo + 3600, lo + 3900);
  select * into x from plants.block_sums(p, lo + 3600, lo + 3900);
  perform pg_temp.ok('SOLAR-790 every inverter covering: the summed block goes, 2 x 83 Wh solar, no grid bought',
    not exists (select 1 from plants.inverter_5m k where k.plant_id = p and k.ts = lo + 3600 and k.sn = '')
    and abs(x.pv - 2 * 1000 * 300 / 3600.0 * 60) < 1 and x.imp = 0, row_to_json(x)::text);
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
  insert into pg_temp.fix_minute (plant_id, ts, pv_w, load_w, batt_w, grid_w, source)
  select p, m, 1000, 600, 300, -100, 'poller' from generate_series(ylo + 21600, ylo + 64800 - 60, 60) m;
  -- 18:00 to 22:00: the battery runs the home (500 W), the grid tops up 100 W and charges nothing
  insert into pg_temp.fix_minute (plant_id, ts, pv_w, load_w, batt_w, grid_w, source)
  select p, m, 0, 600, -500, 100, 'poller' from generate_series(ylo + 64800, ylo + 79200 - 60, 60) m;
  f := plants.day_flows_raw(p, y);
  perform pg_temp.ok('SOLAR-715 raw flows: solar to home, battery, grid; battery and grid to home',
    abs(f[1] - 7.2) < 1e-6 and abs(f[2] - 3.6) < 1e-6 and abs(f[3] - 1.2) < 1e-6 and abs(f[4] - 2) < 1e-6
    and f[5] = 0 and abs(f[6] - 0.4) < 1e-6 and f[7] = 0, f::text);
  -- the brand's finished day row: home 9 kWh against the 9.6 the readings give
  insert into public.plant_energy (plant_id, bucket, period, pv_kwh, load_kwh, imp_kwh, exp_kwh, chg_kwh, dischg_kwh, synced_at)
  values (p, 'day', y, 12, 9, 0.4, 1.2, 3.6, 2, now() + interval '1 day');
  r := plants.day_figures(p, y);
  perform pg_temp.ok('SOLAR-715 the home''s flows come down to its 9 kWh, solar''s with them',
    abs(r.pv_home + r.batt_home + r.grid_home - 9) < 1e-6 and r.pv_home + r.pv_batt + r.pv_grid <= 12 + 1e-9, row_to_json(r)::text);
  perform pg_temp.ok('SOLAR-715 the day row: totals, final, measured, independence', r.load = 9 and r.final and r.measured
    and r.independence = round(100 * (1 - 0.4 / 9), 1), row_to_json(r)::text);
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
  -- from 1,000 kWh the total as shown is whole kWh (plants.shown_kwh, energyParts since SOLAR-794)
  perform pg_temp.ok('SOLAR-715 from 1,000 kWh the shown total is whole kWh', abs(f[1] + f[2] - 1004) < 1e-9, f::text);
  -- today: the answer carries today's flows, within today's totals
  perform pg_temp.inv(q, 'FL2');
  insert into pg_temp.fix_minute (plant_id, ts, pv_w, load_w, batt_w, grid_w, source)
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
  insert into pg_temp.fix_minute (plant_id, ts, pv_w, load_w, batt_w, grid_w, source)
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
    extract(epoch from due1)::bigint % 300 = plants.trend_offset(p) or extract(epoch from due2)::bigint % 300 = plants.trend_offset(q),
    format('%s %s / %s %s', plants.trend_offset(p), extract(epoch from due1)::bigint % 300, plants.trend_offset(q), extract(epoch from due2)::bigint % 300));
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
  -- SOLAR-742: 49 plant ids made one after the other tick their trends in all 5 minutes (plant % 300
  -- put them in two), each at the same second every time, and the build ticks at that second
  perform pg_temp.ok('SOLAR-742 49 consecutive ids spread over all 5 minutes, each always the same second',
    (select count(distinct plants.trend_offset(sp742a.id742) / 60) = 5
            -- the same second on every server: pinned values, so a change of hash moves no plant unseen
            and plants.trend_offset(495944) = 168 and plants.trend_offset(538820) = 243 and plants.trend_offset(1000000000047) = 183
            and bool_and(plants.trend_offset(sp742a.id742) between 0 and 299) and max(sp742c.cnt742) <= 20
       from generate_series(1000000000000::bigint, 1000000000048) sp742a(id742)
       cross join lateral (select count(*) cnt742 from generate_series(1000000000000::bigint, 1000000000048) sp742b(id742)
                            where plants.trend_offset(sp742b.id742) / 60 = plants.trend_offset(sp742a.id742) / 60) sp742c));
  update plants.now set trends_at = to_timestamp(((extract(epoch from pg_temp.at(t + 600))::bigint - plants.trend_offset(p)) / 300) * 300 + plants.trend_offset(p) - 1) where plant = p;
  perform plants.now_save(p, pg_temp.at(t + 600), false, true);
  perform pg_temp.ok('SOLAR-742 the job ticks a plant one second past its trend second',
    (select trends_at = pg_temp.at(t + 600) from plants.now where plant = p));
  -- a past day older than the 30: its figures from its day row, with the day's reply
  perform set_config('request.jwt.claims', json_build_object('sub', (select user_id from plants.logins where id = pg_temp.login(p)), 'role', 'authenticated')::text, true);
  set local role authenticated;
  f := public.api_day(d - 35, p);
  reset role;
  perform set_config('request.jwt.claims', '', true);
  -- SOLAR-800: as Where it went shows it, from that row
  perform pg_temp.ok('SOLAR-715 a past day''s reply carries its day row', (f->'split'->'total'->>'solar')::numeric = 10
    and f->'split'->'solar'->0 = '["Home", 6]'::jsonb, f->>'split');
  perform pg_temp.ok('SOLAR-715 a report waits for yesterday''s row with its last uploads',
    not public.day_rows_ready(q, d - 1) or not exists (select 1 from pg_temp.fix_minute a where a.plant_id = q and a.ts >= d0 - 86400 and a.ts < d0));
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
  insert into pg_temp.fix_minute (plant_id, ts, pv_w, load_w, batt_w, grid_w, source)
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
  -- the refill's minutes become blocks (SOLAR-790 plan 3b), and no block is built for time still to
  -- come (plants.blocks_build): before 08:30 local they cannot count yet
  if extract(epoch from now())::bigint < d0 + 8 * 3600 + 1800 then
    raise warning 'skip  SOLAR-735: its refill minutes (to 08:30 local) are still to come';
    return;
  end if;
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
      from (select d0 + 7 * 3600 as m union all select generate_series(d0 + 8 * 3600, d0 + 8 * 3600 + 1740, 60)) x), 'plantfeed', pg_temp.at(t + 30));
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
-- days', kept the old sign until midnight (today) or for good (the day rows). 55 one-minute rows, the
-- last held 5 minutes: an hour, 2 kWh. SOLAR-790 plan 3b: the
-- battery is the inverter's own readings and blocks (the raw watts; plants.block_rows reads them
-- under the plant's sign), not plant minutes
do $$
declare p bigint := pg_temp.plant('990737001'); d0 bigint := (select d0 from tz); y bigint := d0 - 86400; t bigint := pg_temp.noon();
        d date := public.today_tz('Africa/Johannesburg'); r jsonb; s jsonb; i int;
begin
  -- today's readings run to 02:00 local, and no block is built for time still to come
  if extract(epoch from now())::bigint < d0 + 2 * 3600 + 300 then
    raise warning 'skip  SOLAR-737: today''s readings (to 02:00 local) are still to come';
    return;
  end if;
  perform pg_temp.inv(p, 'B1');
  update public.plant_config set batt_positive_means = 'charging' where plant_id = p;
  -- yesterday 00:00-00:59: +2000 W raw, the charge steady (no vote): 2 kWh charged as the plant is set
  for i in 0 .. 54 loop
    insert into public.readings (plant_id, sn, ts, status, batt_soc, batt_power_w, batt_w, carried)
    values (p, 'B1', y + i * 60, 1, 50, 2000, 2000, false);
  end loop;
  -- today 01:00-01:59: -2000 W raw while the charge climbs, so + is discharging: 2 kWh discharged as set
  for i in 0 .. 54 loop
    insert into public.readings (plant_id, sn, ts, status, batt_soc, batt_power_w, batt_w, carried)
    values (p, 'B1', d0 + 3600 + i * 60, 1, 20 + i / 5, -2000, -2000, false);
  end loop;
  perform plants.blocks_build(p, y, d0 + 7200);
  insert into plants.day_energy select f.* from plants.day_figures(p, d - 1) f;
  perform pg_temp.st(p, t);
  perform pg_temp.ok('SOLAR-737 before the decision: 2 kWh discharged today',
    (select (o.answer->'figures'->'today'->>'chg')::numeric = 0 and (o.answer->'figures'->'today'->>'dischg')::numeric = 2 from plants.now o where o.plant = p),
    (select o.answer->'figures'->>'today' from plants.now o where o.plant = p));
  perform pg_temp.ok('SOLAR-737 before the decision: yesterday 2 kWh charged',
    (select abs(e.chg - 2) < 1e-4 and e.dischg = 0 from plants.day_energy e where e.plant_id = p and e.day = d - 1),
    (select row_to_json(e)::text from plants.day_energy e where e.plant_id = p and e.day = d - 1));
  r := public.batt_sign_detect(p, 'charging');
  perform pg_temp.ok('SOLAR-737 the decision turns the sign', (r->>'detected') = 'discharging' and (r->'flipped'->>'readings')::int > 0, r::text);
  -- the next build, a minute on: its kept sums are of the old sign
  s := pg_temp.st(p, t + 60);
  perform pg_temp.ok('SOLAR-737 the next build sums today again: 2 kWh charged, none discharged',
    (s->'figures'->'today'->>'chg')::numeric = 2 and (s->'figures'->'today'->>'dischg')::numeric = 0, s->'figures'->>'today');
  perform plants.day_energy_run();
  perform pg_temp.ok('SOLAR-737 yesterday''s day row is built again with the new sign',
    (select e.chg = 0 and abs(e.dischg - 2) < 1e-4 from plants.day_energy e where e.plant_id = p and e.day = d - 1),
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
  -- SOLAR-808: the shares the app shows, the server's: no panel size, none. SOLAR-885: the home's 900 W as
  -- Power flow's home bar has it, the battery's 1300 W and the grid's 100 W first, so none from solar
  perform pg_temp.ok('SOLAR-885 live: home from solar is the home bar''s, no panel share without a size',
    (s->'live'->>'homeSolarPct')::int = 0 and s->'live'->'shares'->'home' = '[["battery", 93], ["grid", 7]]'::jsonb
    and s->'live'->'shares'->'sun' = '[]'::jsonb and s->'live'->'pvPct' = 'null'::jsonb, s->>'live');
  update public.plant_config set system_kwp = 12 where plant_id = p;
  s := pg_temp.st(p, t);
  perform pg_temp.ok('SOLAR-808 live: 3 kW of 12 kW panels is 25 %', (s->'live'->>'pvPct')::int = 25, s->>'live');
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
  l := public.api_equipment(p)->'inverters';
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
  -- SOLAR-907: the share rows' switch went with the rows
  perform pg_temp.ok('SOLAR-907 no share rows switch', not (s->'config' ? 'showShares'), s->>'config');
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
-- SOLAR-899: right after a reconnect. Times from the transaction's now(), the reconnect's time
-- (the logins trigger stamps reconnected_at with now()).
-- ---------------------------------------------------------------------------------------------
do $$
declare p bigint := pg_temp.plant('990705899'); l uuid; r0 bigint := extract(epoch from now())::bigint / 60 * 60; s jsonb;
begin
  l := pg_temp.login(p);
  perform pg_temp.inv(p, 'A1');
  perform pg_temp.rd(p, 'A1', r0 - 7200, r0 - 7200);
  -- signed out for two hours, then reconnected; the first try after it fails on our side (a 504)
  update plants.logins set status = 'needs_reconnect', last_ok_at = now() - interval '2 hours', last_try_at = now() - interval '2 hours' where id = l;
  update plants.logins set status = 'ok', last_try = 'ours', last_try_at = now() where id = l;
  perform pg_temp.ok('SOLAR-899 one failure of ours inside 3 min of a reconnect: Reconnected, not Couldn''t refresh',
    plants.login_word(l, now() + interval '60 seconds') = 'reconnected', plants.login_word(l, now() + interval '60 seconds'));
  s := pg_temp.st(p, r0 + 60);
  perform pg_temp.ok('SOLAR-899 ... the plant says Reconnected', s->>'reason' = 'reconnected', s->>'reason');
  perform pg_temp.ok('SOLAR-899 failing on our side 3 min after the reconnect: Couldn''t refresh',
    plants.login_word(l, now() + interval '200 seconds') = 'couldnt_refresh', plants.login_word(l, now() + interval '200 seconds'));
  update plants.logins set last_try = 'vendor' where id = l;
  perform pg_temp.ok('SOLAR-899 SunSynk failing under 10 min after a reconnect: not SunSynk down',
    plants.login_word(l, now() + interval '300 seconds') = 'reconnected', plants.login_word(l, now() + interval '300 seconds'));
end $$;
do $$
declare p bigint := pg_temp.plant('990705898'); l uuid; r0 bigint := extract(epoch from now())::bigint / 60 * 60; s jsonb;
begin
  l := pg_temp.login(p);
  perform pg_temp.inv(p, 'BM'); perform pg_temp.inv(p, 'BS');
  update plants.logins set status = 'needs_reconnect' where id = l;
  update plants.logins set status = 'ok', last_try = 'ok', last_try_at = now(), last_ok_at = now() where id = l;
  -- the alert step has both uploads from before the sign-in stopped, two hours ago
  insert into private.inverter_alert_state (plant_id, sn, last_dev, new_ts)
  values (p, 'BM', r0 - 7200, r0 - 7200), (p, 'BS', r0 - 7200, r0 - 7200);
  -- the master uploads at once; the slave's rows carry its old upload (it uploads every 5 min)
  for i in 1 .. 3 loop
    perform pg_temp.rd(p, 'BM', r0 + i * 60, r0 + i * 60 - 10);
    perform pg_temp.rd(p, 'BS', r0 + i * 60, r0 - 7200);
  end loop;
  s := pg_temp.st(p, r0 + 180);
  perform pg_temp.ok('SOLAR-899 the slave silent 3 min after a reconnect: Live', s->>'status' = 'live', s::text);
  perform pg_temp.ok('SOLAR-899 ... the slave waits, not "not reporting" (no 1 of 2)', s->'inverters'->'BS'->>'state' = 'waiting', s->>'inverters');
  perform pg_temp.ok('SOLAR-899 ... no reason, not faded', s->>'reason' is null and not (s->>'faded')::boolean, s::text);
  perform pg_temp.ok('SOLAR-899 ... built again when the wait ends', (select due_at from plants.now where plant = p) <= pg_temp.at(r0 + 901), (select due_at from plants.now where plant = p)::text);
  -- still silent 15 min after the reconnect: not reporting, Delayed, as before
  for i in 4 .. 16 loop
    perform pg_temp.rd(p, 'BM', r0 + i * 60, r0 + i * 60 - 10);
    perform pg_temp.rd(p, 'BS', r0 + i * 60, r0 - 7200);
  end loop;
  s := pg_temp.st(p, r0 + 960);
  perform pg_temp.ok('SOLAR-899 the slave still silent 15 min after: not reporting', s->'inverters'->'BS'->>'state' = 'not_reporting', s->>'inverters');
  perform pg_temp.ok('SOLAR-899 ... Delayed (1 of 2)', s->>'status' = 'delayed', s->>'status');
end $$;
do $$
declare p bigint := pg_temp.plant('990705896'); l uuid; r0 bigint := extract(epoch from now())::bigint / 60 * 60; s jsonb;
begin
  -- the master reads once after the reconnect, then goes quiet; a 15-minute logger's slave (900 s
  -- hold) would wait longer than the master stays reporting: it waits for nobody then
  l := pg_temp.login(p);
  perform pg_temp.inv(p, 'DM'); perform pg_temp.inv(p, 'DS');
  update plants.logins set status = 'needs_reconnect' where id = l;
  update plants.logins set status = 'ok', last_try = 'ok', last_try_at = now(), last_ok_at = now() where id = l;
  insert into private.inverter_alert_state (plant_id, sn, last_dev, new_ts)
  values (p, 'DM', r0 - 7200, r0 - 7200), (p, 'DS', r0 - 7200, r0 - 7200);
  insert into plants.inverter_holds (plant_id, sn, live_s, history_s) values (p, 'DM', 120, 360), (p, 'DS', 900, 360);
  perform pg_temp.rd(p, 'DM', r0 + 60, r0 + 50);
  for i in 1 .. 17 loop
    perform pg_temp.rd(p, 'DS', r0 + i * 60, r0 - 7200);
  end loop;
  s := pg_temp.st(p, r0 + 1020);
  perform pg_temp.ok('SOLAR-899 the master quiet again: the slave does not wait', s->'inverters'->'DS'->>'state' = 'not_reporting'
    and s->'inverters'->'DM'->>'state' = 'not_reporting', s->>'inverters');
  perform pg_temp.ok('SOLAR-899 ... Delayed, faded', s->>'status' = 'delayed' and (s->>'faded')::boolean, s::text);
end $$;
do $$
declare p bigint := pg_temp.plant('990705895'); l uuid; l2 uuid := gen_random_uuid(); r0 bigint := extract(epoch from now())::bigint / 60 * 60; s jsonb;
begin
  -- a second login reconnects while the first kept reading: a slave dead for two hours stays not reporting
  l := pg_temp.login(p);
  perform pg_temp.inv(p, 'EM'); perform pg_temp.inv(p, 'ES');
  insert into plants.logins (id, account, user_id, brand, kind, username, status, linked_at, last_try, last_try_at, last_ok_at)
  select l2, x.account, x.user_id, x.brand, 'login', 'second', 'needs_reconnect', now() - interval '1 day', 'ok', now(), now()
    from plants.logins x where x.id = l;
  insert into plants.login_plants (login, plant, last_seen_at, linked_at) values (l2, p, now(), now());
  update plants.logins set status = 'ok' where id = l2;
  insert into private.inverter_alert_state (plant_id, sn, last_dev, new_ts)
  values (p, 'EM', r0 - 7200, r0 - 7200), (p, 'ES', r0 - 7200, r0 - 7200);
  for i in 1 .. 3 loop
    perform pg_temp.rd(p, 'EM', r0 + i * 60, r0 + i * 60 - 10);
    perform pg_temp.rd(p, 'ES', r0 + i * 60, r0 - 7200);
  end loop;
  s := pg_temp.st(p, r0 + 180);
  perform pg_temp.ok('SOLAR-899 another login kept reading: the dead slave does not wait', s->'inverters'->'ES'->>'state' = 'not_reporting', s->>'inverters');
  perform pg_temp.ok('SOLAR-899 ... Delayed', s->>'status' = 'delayed', s->>'status');
end $$;
do $$
declare p bigint := pg_temp.plant('990705897'); l uuid; r0 bigint := extract(epoch from now())::bigint / 60 * 60; s jsonb;
begin
  -- nothing read since the reconnect: no inverter waits, the plant says Reconnected as before
  l := pg_temp.login(p);
  perform pg_temp.inv(p, 'CM'); perform pg_temp.inv(p, 'CS');
  update plants.logins set status = 'needs_reconnect' where id = l;
  update plants.logins set status = 'ok', last_try = 'ok', last_try_at = now(), last_ok_at = now() where id = l;
  insert into private.inverter_alert_state (plant_id, sn, last_dev, new_ts)
  values (p, 'CM', r0 - 7200, r0 - 7200), (p, 'CS', r0 - 7200, r0 - 7200);
  perform pg_temp.rd(p, 'CM', r0 - 7200, r0 - 7200);
  perform pg_temp.rd(p, 'CS', r0 - 7200, r0 - 7200);
  s := pg_temp.st(p, r0 + 120);
  perform pg_temp.ok('SOLAR-899 nothing new since the reconnect: no inverter waits', s->'inverters'->'CS'->>'state' = 'not_reporting'
    and s->'inverters'->'CM'->>'state' = 'not_reporting', s->>'inverters');
  perform pg_temp.ok('SOLAR-899 ... Reconnected', s->>'reason' = 'reconnected', s::text);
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
