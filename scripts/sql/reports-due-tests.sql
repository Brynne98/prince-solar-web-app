-- SOLAR-725: private.reports_due holds a report back by the plant's first day of data
-- (plants.day_energy), not its link date: a login linked again yesterday on a plant with a
-- year of data still gets every report. Monday 1 January 2029 has all three due.
-- LOCAL database only, with every migration applied. One transaction, rolled back.
-- Exit 0: every check passed. A failed check raises, so psql exits 3.
\set ON_ERROR_STOP 1
begin;
create temp table t(step text, got text, want text);
do $$
declare
  u uuid := gen_random_uuid(); a uuid;
  now_ts timestamptz := '2029-01-01 07:30 Africa/Johannesburg';
  pa bigint; pb bigint; pc bigint; pd bigint;
  due text;
begin
  insert into auth.users (id, email, created_at) values (u, 'rd@reports-due.test', '2028-01-01');
  insert into billing.accounts (user_id, market, created_at) values (u, 'ZA', '2028-01-01') returning id into a;
  perform plants.link_login(a, 'sunsynk', 'rd', '[{"id": 990725001, "name": "A"}, {"id": 990725002, "name": "B"},
                                                 {"id": 990725003, "name": "C"}, {"id": 990725004, "name": "D"}]'::jsonb,
                            '2028-01-01', 'owner', gen_random_uuid());
  pa := plants.plant_for('sunsynk', '990725001'); pb := plants.plant_for('sunsynk', '990725002');
  pc := plants.plant_for('sunsynk', '990725003'); pd := plants.plant_for('sunsynk', '990725004');
  -- A: data all of 2028, login linked again yesterday. B: linked a year ago, data from 30 Dec
  -- (2 days). C: data from 29 Dec (3 days). D: linked a year ago, no data.
  update plants.login_plants set linked_at = '2028-12-31 12:00 Africa/Johannesburg' where plant = pa;
  insert into plants.day_energy (plant_id, day, pv_home, pv_batt, pv_grid, batt_home, batt_grid, grid_home, grid_batt,
                                 measured, final, has_batt, has_grid)
  select x.p, g::date, 0, 0, 0, 0, 0, 0, 0, true, true, true, true
    from (values (pa, date '2028-01-01'), (pb, date '2028-12-30'), (pc, date '2028-12-29')) x(p, first)
   cross join generate_series(x.first, '2028-12-31', interval '1 day') g;

  select string_agg(r.period, ',' order by r.period) into due from private.reports_due(now_ts) r where r.user_id = u and r.plant_id = pa;
  insert into t values ('linked again yesterday, a year of data: every report', due, 'month,week,year');
  select string_agg(r.period, ',' order by r.period) into due from private.reports_due(now_ts) r where r.user_id = u and r.plant_id = pb;
  insert into t values ('linked a year ago, 2 days of data: none', due, null);
  select string_agg(r.period, ',' order by r.period) into due from private.reports_due(now_ts) r where r.user_id = u and r.plant_id = pc;
  insert into t values ('3 days of data: the week only', due, 'week');
  select string_agg(r.period, ',' order by r.period) into due from private.reports_due(now_ts) r where r.user_id = u and r.plant_id = pd;
  insert into t values ('no data: none', due, null);
  select string_agg(r.period, ',' order by r.period) into due
    from private.reports_due('2029-01-01 06:59 Africa/Johannesburg') r where r.user_id = u;
  insert into t values ('before 07:00: none', due, null);
  select r.d::text into due from private.reports_due(now_ts) r where r.user_id = u and r.plant_id = pa and r.period = 'week';
  insert into t values ('the report''s day is the plant''s local day', due, '2029-01-01');
end $$;
select step, got, want, case when got is not distinct from want then 'ok' else 'WRONG' end as result from t;
do $$ begin
  if exists (select 1 from t where got is distinct from want) then raise exception 'reports-due tests failed'; end if;
  raise notice 'all % checks passed', (select count(*) from t);
end $$;
rollback;
