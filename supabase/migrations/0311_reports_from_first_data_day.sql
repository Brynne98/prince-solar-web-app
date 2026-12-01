-- SOLAR-725: a report waits for a few days of the plant's data (3 for a week, 7 for a month,
-- 30 for a year), counted from its first day in plants.day_energy. Was: from
-- user_plants.linked_at, which moves when a login is linked again, so a plant with months of
-- data got no report. A plant with no day rows yet gets none.
create or replace function private.reports_due(p_now timestamp with time zone)
 returns table(user_id uuid, plant_id bigint, d date, period text)
 language sql
 stable
 set search_path to 'public', 'private', 'pg_temp'
as $function$
  with loc as (
    select pu.user_id, pu.plant_id, timezone(public.plant_tz(pu.plant_id), p_now) as t,
           (select min(de.day) from plants.day_energy de where de.plant_id = pu.plant_id) as first_day
      from plants.user_plants pu
  )
  select l.user_id, l.plant_id, l.t::date, p.period
    from loc l, lateral (values ('week', 3), ('month', 7), ('year', 30)) p(period, min_days)
   where extract(hour from l.t) >= 7
     and case p.period when 'week'  then extract(isodow from l.t) = 1
                       when 'month' then extract(day from l.t) = 1
                       else extract(day from l.t) = 1 and extract(month from l.t) = 1 end
     -- the days from the first data day to the day before the report: at least min_days
     and l.first_day <= l.t::date - p.min_days
$function$;
