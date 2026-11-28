CREATE OR REPLACE FUNCTION public.poll_run_started(p_ts bigint, p_shard integer)
 RETURNS void
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
  insert into private.reader_starts (minute, shard, started_at) values (to_timestamp(p_ts), p_shard, now())
  on conflict (minute, shard) do update set started_at = coalesce(private.reader_starts.started_at, excluded.started_at)
$function$;
