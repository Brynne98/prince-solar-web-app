CREATE OR REPLACE FUNCTION history.shards(p_at timestamp with time zone DEFAULT now())
 RETURNS TABLE(shard integer, shards integer)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- SOLAR-1008: return 0 rows on idle minutes instead of scanning billing.reading_routes and
  -- invoking empty history Edge functions. When work is due, output is identical to before.
  with gate as materialized (select history.work_due(p_at) as on_work),
       n as (
         select greatest(1, ceil(count(distinct r.lane) / 25.0))::integer as k
           from billing.reading_routes(p_at) r
          where (select on_work from gate)
       )
  select g, n.k
    from n, generate_series(0, n.k - 1) g
   where (select on_work from gate)
$function$;
