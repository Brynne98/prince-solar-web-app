CREATE OR REPLACE FUNCTION public.poll_run_started(p_ts bigint, p_shard integer, p_shards integer DEFAULT NULL::integer, p_recall boolean DEFAULT false)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare r private.reader_starts;
begin
  -- false: reader_watch has called this group again for the minute, so the late original stops
  -- (two runs would both write the logins' outcomes, SOLAR-690 review)
  insert into private.reader_starts as x (minute, shard, shards, started_at)
  values (to_timestamp(p_ts), p_shard, p_shards, now())
  on conflict (minute, shard) do update set started_at = coalesce(x.started_at, excluded.started_at)
  returning * into r;
  return p_recall or r.recalled_at is null;
end $function$;
