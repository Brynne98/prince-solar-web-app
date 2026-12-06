CREATE OR REPLACE FUNCTION history.totals_queue(p_at timestamp with time zone DEFAULT now())
 RETURNS integer
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- run hourly; each plant once per local day, at the first run after 00:10 there (by date, not by
  -- hour: a day with a clock change or a missed run still gets its fetch)
  with due as (
    select r.plant, (p_at at time zone plants.tz(r.plant))::date as day
      from (select distinct plant from billing.reading_routes(p_at)) r
     where (p_at at time zone plants.tz(r.plant))::time >= time '00:10'
  ),
  mark as (
    insert into history.totals_days as d (plant_id, day)
    -- plant id up, here and below: the one lock order on History's rows (SOLAR-815)
    select plant, day from due order by plant
    on conflict (plant_id) do update set day = excluded.day where d.day < excluded.day
    returning d.plant_id as plant
  ),
  ins as (
    insert into history.totals as t (plant, full_sweep, due_at)
    -- this year and the last 2 months; in full while a finished month lacks its day rows
    -- (SOLAR-790: finished months are not fetched again, so no weekly sweep)
    select m.plant, history.months_missing(m.plant, p_at), p_at
      from mark m order by m.plant
    on conflict (plant) do update set full_sweep = t.full_sweep or excluded.full_sweep, due_at = least(t.due_at, excluded.due_at)
    returning 1)
  select count(*)::integer from ins
$function$;
