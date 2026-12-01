CREATE OR REPLACE FUNCTION private.fn_call_states()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
begin
  -- plpgsql, not sql: net._http_response is missing on the local stack, and a sql body is
  -- checked when it is created.
  -- 0306: each call's outcome is kept on its row once known. pg_net keeps answers 6 hours, and a
  -- job called a few times a day (history check, trim) needs its call before last too.
  update private.fn_calls f
     set outcome = case when r.timed_out then 'timeout' when r.error_msg is not null then 'error'
                        when r.status_code between 200 and 299 then 'ok' else r.status_code::text end,
         error = nullif(left(coalesce(r.error_msg, ''), 200), '')
    from net._http_response r
   where r.id = f.id and f.outcome is null;
  -- within pg_net's 6 hours only: an older call's answer may simply be gone (the calls from before
  -- 0306), and stays undecided
  update private.fn_calls f set outcome = 'no answer'
   where f.outcome is null and f.at < now() - f.timeout_ms * interval '1 millisecond' - interval '2 minutes'
     and f.at > now() - interval '5 hours'
     and not exists (select 1 from net._http_response r where r.id = f.id);

  return (with decided as (
    select f.fn, f.shard, f.at, nullif(f.outcome, 'ok') as bad, f.error,
           row_number() over (partition by f.fn, f.shard order by f.at desc) as rn
      from private.fn_calls f
     where f.outcome is not null
  ), last as (
    -- a shard counts while its last call is within 5 hours of its function's last call: the group
    -- counts of history's queue and the reader change, and an old shard's last call stays 2 days
    select l.* from (select * from decided where rn = 1) l
     where l.at > (select max(x.at) from decided x where x.fn = l.fn and x.rn = 1) - interval '5 hours'
  ), shard_state as (
    -- a shard fails when its last two calls were both bad; its last good clears it; one bad call
    -- alone keeps the state (null)
    select d.fn, d.shard,
           case when bool_or(d.bad is not null) filter (where d.rn = 1) is not true then false
                when bool_or(d.bad is not null) filter (where d.rn = 2) then true end as failing
      from decided d
     where d.rn <= 2 and exists (select 1 from last l where l.fn = d.fn and l.shard is not distinct from d.shard)
     group by d.fn, d.shard
  )
  select coalesce(jsonb_agg(jsonb_build_object(
           'fn', fns.fn,
           'failing', (select case when bool_or(s.failing) then true when bool_and(s.failing is not null) then false end
                         from shard_state s where s.fn = fns.fn),
           'result', (select string_agg(distinct l.bad, ',') from last l where l.fn = fns.fn),
           'error', (select max(l.error) from last l where l.fn = fns.fn and l.bad is not null),
           'last_call', (select max(l.at) from last l where l.fn = fns.fn),
           'failed_1h', (select count(*) from decided d where d.fn = fns.fn and d.bad is not null and d.bad <> 'no answer'
                                                         and d.at > now() - interval '1 hour'))
           order by fns.fn), '[]')
    from (select distinct fn from private.fn_calls where at > now() - interval '2 days') fns);
end $function$;
