CREATE OR REPLACE FUNCTION private.reader_call(p_minute timestamp with time zone)
 RETURNS integer
 LANGUAGE sql
 SET search_path TO ''
AS $function$
  select count(private.call_fn('poll', jsonb_build_object('shard', s.shard, 'shards', s.shards, 'delay_ms', s.delay_ms,
                                                          'ts', extract(epoch from date_trunc('minute', p_minute))::bigint), 55000))::int
    from private.poll_shards() s
$function$;
