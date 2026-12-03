CREATE OR REPLACE FUNCTION private.admin_requests()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- the last 8 days' requests, today last; a day with no row was not counted
  with t as (select (now() at time zone plants.market_tz())::date as d),
       c as materialized (select k.* from t cross join lateral plants.calls_since(t.d - 7) k)
  select jsonb_build_object(
    'days', (select jsonb_agg(jsonb_build_object('day', g::date, 'calls', (select sum(c.calls) from c where c.day = g::date)) order by g)
               from t cross join lateral generate_series(t.d - 7, t.d, interval '1 day') g),
    'failed', (select coalesce(sum(c.failed), 0) from c, t where c.day > t.d - 7),
    'slowest_ms', (select max(c.ms_max) from c, t where c.day = t.d),
    'kinds', (select coalesce(jsonb_agg(jsonb_build_object('kind', c.kind, 'calls', c.calls, 'ms', round(c.ms::numeric / nullif(c.calls, 0)))
                                        order by c.calls desc, c.kind), '[]') from c, t where c.day = t.d - 1))
$function$;
