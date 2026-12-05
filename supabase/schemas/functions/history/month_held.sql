CREATE OR REPLACE FUNCTION history.month_held(p_plant bigint, p_month date)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- a finished month's day rows are held when every day of it has one, or after 3 fetches (days
  -- the brand never had, before commissioning or a dead logger, don't come on a 4th try)
  -- (SOLAR-790 (a): a month with only some days fetched no longer counts as held)
  select (select count(*) from public.plant_energy e
           where e.plant_id = p_plant and e.bucket = 'day'
             and e.period >= p_month and e.period < (p_month + interval '1 month')::date)
         >= extract(day from (p_month + interval '1 month' - interval '1 day'))
      or coalesce((select f.tries >= 3 from history.month_fetches f where f.plant_id = p_plant and f.month = p_month), false)
$function$;
