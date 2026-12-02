CREATE OR REPLACE FUNCTION billing.given_end(p_account uuid, p_months integer, p_from timestamp with time zone DEFAULT now())
 RETURNS timestamp with time zone
 LANGUAGE sql
 STABLE
 SET search_path TO 'billing', 'pg_temp'
AS $function$
  select ceil_day at time zone tz from (
    select tz, case when l = date_trunc('day', l) then l else date_trunc('day', l) + interval '1 day' end as ceil_day
      from (select coalesce(a.time_zone, m.default_time_zone) as tz,
                   (p_from at time zone coalesce(a.time_zone, m.default_time_zone)) + make_interval(months => p_months) as l
              from billing.accounts a join billing.markets m on m.code = a.market where a.id = p_account) x) y
$function$;
