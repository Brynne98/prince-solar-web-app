CREATE OR REPLACE FUNCTION public.poll_run_started(p_ts bigint, p_shard integer, p_shards integer DEFAULT NULL::integer, p_recall boolean DEFAULT false)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  perform public.jobs_renew();   -- a function reached this database: its jobs may run (0339)
  -- true for the first run to claim the group's minute, false for any other: a second copy of a
  -- call, an original after a re-call that started, a re-call after the original (two runs would
  -- both write the minute and the logins' outcomes, SOLAR-690 review). Whichever comes first
  -- reads, so a late original still saves a minute whose re-call was lost (SOLAR-711). p_recall is
  -- kept for the poll from before 0305. A run planned with another group count than the minute's
  -- first started run stops: its groups would overlap (the fleet grew or shrank meanwhile). One
  -- claim of a minute at a time, so two plans can't both pass this check.
  perform pg_advisory_xact_lock(711, (p_ts / 60)::int);
  if exists (select 1 from private.reader_starts y
              where y.minute = to_timestamp(p_ts) and y.started_at is not null and y.shards is distinct from p_shards) then
    return false;
  end if;
  insert into private.reader_starts as x (minute, shard, shards, started_at)
  values (to_timestamp(p_ts), p_shard, p_shards, now())
  on conflict (minute, shard) do update set started_at = excluded.started_at, shards = coalesce(x.shards, excluded.shards)
   where x.started_at is null and (x.shards is null or x.shards is not distinct from excluded.shards);
  return found;
end $function$;
