CREATE OR REPLACE FUNCTION public.poll_run_arrived(p_ts bigint, p_shard integer, p_shards integer DEFAULT NULL::integer)
 RETURNS void
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
  insert into private.reader_starts as x (minute, shard, shards, arrived_at)
  values (to_timestamp(p_ts), p_shard, p_shards, now())
  on conflict (minute, shard) do update set arrived_at = coalesce(x.arrived_at, excluded.arrived_at)
$function$;
