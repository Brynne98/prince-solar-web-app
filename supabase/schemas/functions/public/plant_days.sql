CREATE OR REPLACE FUNCTION public.plant_days(p_plant bigint, p_from date, p_to date, p_months boolean DEFAULT false)
 RETURNS TABLE(period date, pv_kwh double precision, load_kwh double precision, imp_kwh double precision)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- the report emails' days (SOLAR-715, SOLAR-807): the screens' day rows with readings
  -- (plants.days_read), kWh as shown. p_months: a row a month, its days summed
  select g.period, plants.shown_kwh(sum(e.pv)), plants.shown_kwh(sum(e.load)), plants.shown_kwh(sum(e.imp))
    from plants.days_read(p_plant, p_from, p_to) e
   cross join lateral (select case when p_months then date_trunc('month', e.day)::date else e.day end as period) g
   group by g.period
   order by g.period
$function$;
