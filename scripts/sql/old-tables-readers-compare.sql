-- SOLAR-790 plan 2: each reader moved off the old 5-minute tables, old against new, on a restored
-- copy of production at the migration before 0419 (LOCAL only). One transaction, rolled back: the
-- readers' answers for every plant with blocks and every day 9-60 days back (past the raw readings), then
-- 0419 (its text without begin/commit, given as :mig), then the same answers again.
--   sed '/^begin;$/d; /^commit;$/d' supabase/migrations/0419_old_5m_tables_go.sql > /tmp/m.sql
--   psql "$RESTORE" -X -v ON_ERROR_STOP=1 -v mig=/tmp/m.sql -f scripts/sql/old-tables-readers-compare.sql
-- Prints per reader: compared, same, differ, and the first differences. Read, not judged by exit code:
-- some readers change on purpose (see 0419's header).
begin;
create temp table rc_days as
  select p.id as plant, d::date as day,
         public.day_start_epoch_tz(d::date, plants.tz(p.id)) as lo, public.day_start_epoch_tz(d::date + 1, plants.tz(p.id)) as hi
    from plants.plants p, generate_series(current_date - 60, current_date - 9, interval '1 day') d
   where exists (select 1 from plants.inverter_5m b where b.plant_id = p.id);
create temp table rc_plants as select distinct plant from rc_days;
create function pg_temp.outs() returns table(reader text, plant bigint, day date, v text) language sql as $$
  select 'inverter_counters day', d.plant, d.day,
         (select c.chg || ' ' || c.dischg from plants.inverter_counters(d.plant, d.lo, d.hi) c) from rc_days d
  union all
  select 'inverter_counters life', p.plant, null,
         (select c.life::text from plants.inverter_counters(p.plant, public.day_start_epoch_tz(current_date, plants.tz(p.plant))) c) from rc_plants p
  union all
  select 'email_hot_days', p.plant, null, public.email_hot_days(p.plant)::text from rc_plants p
  union all
  select 'q_grid_feed_scale', p.plant, null, public.q_grid_feed_scale(p.plant)::text from rc_plants p
  union all
  select 'grid_minutes', d.plant, d.day,
         (select count(*) filter (where g.present) || ' on ' || count(*) filter (where not g.present) || ' off'
            from private.grid_minutes(d.plant, d.lo, d.hi) g) from rc_days d
  union all
  select 'has_extras', d.plant, d.day, history.has_extras(d.plant, d.day)::text from rc_days d
  union all
  -- the temperatures drawn: each inverter's AC and DC per slot, and the output-off runs
  select 'api_inverter_history temps', d.plant, d.day,
         (select string_agg(i->>'sn' || ':' || coalesce((select string_agg(coalesce(round((pt->>'ac')::numeric)::text, '-') || '/' || coalesce(round((pt->>'dc')::numeric)::text, '-'), ',')
                                                           from jsonb_array_elements(i->'points') pt), ''), ' | ' order by i->>'sn')
            from jsonb_array_elements(public.api_inverter_history(d.day, d.plant)->'inverters') i) from rc_days d
  union all
  select 'api_inverter_history outRuns', d.plant, d.day, (public.api_inverter_history(d.day, d.plant)->'outRuns')::text from rc_days d
  union all
  select 'api_equipment', p.plant, null,
         (select string_agg((i->>'sn') || ' ' || coalesce(i->>'readAt', '-'), ', ' order by i->>'sn')
            from jsonb_array_elements(public.api_equipment(p.plant)->'inverters') i) from rc_plants p
$$;
create temp table rc_old as select * from pg_temp.outs();
\i :mig
create temp table rc_new as select * from pg_temp.outs();
select o.reader, count(*) as compared, count(*) filter (where o.v is not distinct from n.v) as same,
       count(*) filter (where o.v is distinct from n.v) as differ
  from rc_old o join rc_new n on n.reader = o.reader and n.plant = o.plant and n.day is not distinct from o.day
 group by 1 order by 1;
-- the first differences: -v lim=N for more (60)
\if :{?lim}
\else
  \set lim 60
\endif
select o.reader, o.plant, o.day, left(o.v, 120) as old, left(n.v, 120) as new
  from rc_old o join rc_new n on n.reader = o.reader and n.plant = o.plant and n.day is not distinct from o.day
 where o.v is distinct from n.v
 order by o.reader, o.plant, o.day
 limit :lim;
rollback;
