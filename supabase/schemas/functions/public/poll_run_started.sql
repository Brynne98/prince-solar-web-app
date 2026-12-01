CREATE OR REPLACE FUNCTION public.poll_run_started(p_ts bigint, p_shard integer, p_shards integer DEFAULT NULL::integer, p_recall boolean DEFAULT false)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  -- true for the first run to claim the group's minute, false for any other: an original after a
  -- re-call, a second copy of a call, a re-call after the original (two runs would both write the
  -- minute and the logins' outcomes, SOLAR-690 review; SOLAR-711)
  insert into private.reader_starts as x (minute, shard, shards, started_at)
  values (to_timestamp(p_ts), p_shard, p_shards, now())
  on conflict (minute, shard) do update set started_at = excluded.started_at, shards = coalesce(x.shards, excluded.shards)
   where x.started_at is null and (p_recall or x.recalled_at is null);
  return found;
end $function$;
