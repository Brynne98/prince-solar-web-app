CREATE OR REPLACE FUNCTION public.job_check_index_fix(p_min_bytes bigint DEFAULT 20971520, p_at timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  f private.index_fixes;
  run record;
  pick record;
  -- the minute the run would start: the busy hours are checked against it
  t time := ((date_trunc('minute', p_at) + interval '1 minute') at time zone 'UTC')::time;
  now_t time := (p_at at time zone 'UTC')::time;
  at_ timestamp;
  jid bigint;
begin
  -- pg_cron: the live project only
  if to_regclass('cron.job_run_details') is null then return null; end if;
  -- one call at a time: two at once would each start a rebuild for the one job
  perform pg_advisory_xact_lock(hashtext('job_check_index_fix'));
  -- the open rebuild: closed once its run has ended (or none started in 30 minutes; a running one is waited for)
  select * into f from private.index_fixes x where x.ended_at is null order by x.id desc limit 1;
  if f.id is not null then
    select r.status, r.return_message, r.start_time, r.end_time into run
      from cron.job_run_details r
     -- by the job's saved id: a called-off job is gone but its run may have started
     where r.jobid = f.job_id and r.start_time >= f.started_at
     order by r.start_time desc limit 1;
    -- pg_cron can hold a due run until a worker is free: not started when the busy hours begin, it is called off and
    -- tried again later. The job is removed first; a run pg_cron starts before that commits is still found later,
    -- so the fix stays open (marked), and goes only if no run has turned up 2 minutes after the call-off
    if run.start_time is null and (f.called_off_at is not null
        or now_t >= time '21:45' and now_t < time '22:20' or now_t >= time '03:10' and now_t < time '07:56') then
      perform cron.unschedule(j.jobid) from cron.job j where j.jobid = f.job_id;
      if f.called_off_at is null then
        update private.index_fixes x set called_off_at = p_at, message = 'called off' where x.id = f.id;
      elsif f.called_off_at < p_at - interval '2 minutes' then
        delete from private.index_fixes x where x.id = f.id;
        f := null;
      end if;
    -- ended, or failed with no end time (pg_cron marks a run cut off by a restart failed, end_time left null)
    elsif run.end_time is not null or run.status in ('failed', 'succeeded')
       or (run.start_time is null and f.started_at < p_at - interval '30 minutes') then
      perform cron.unschedule(j.jobid) from cron.job j where j.jobid = f.job_id;
      update private.index_fixes x
         set ended_at = coalesce(run.end_time, p_at), ok = coalesce(run.status = 'succeeded', false),
             after_bytes = pg_relation_size(to_regclass(x.idx)),
             message = coalesce(left(run.return_message, 500), 'no run in 30 minutes')
       where x.id = f.id;
      f := null;
    end if;
  end if;
  -- none open: the most oversized index whose last rebuild ended a week ago (or never), outside the busy hours
  if f.id is null and not (t >= time '21:45' and t < time '22:20') and not (t >= time '03:10' and t < time '07:56') then
    select s.idx, s.bytes, s.rows into pick
      from (select x.indexrelid::regclass::text as idx, pg_relation_size(x.indexrelid) as bytes,
                   greatest(c.reltuples, st.n_live_tup, 0)::bigint as rows, x.indisvalid
              from pg_index x join pg_class c on c.oid = x.indrelid
              left join pg_stat_all_tables st on st.relid = x.indrelid
             where x.indrelid = 'public.inverter_history'::regclass) s
     where s.indisvalid and s.bytes > p_min_bytes and s.bytes > 4 * 40 * s.rows
       and not exists (select 1 from private.index_fixes y where y.idx = s.idx and y.ended_at > p_at - interval '7 days')
     order by s.bytes desc limit 1;
    if pick.idx is not null then
      -- the next minute in pg_cron's own zone, once (the job is removed when the run is seen, so no yearly repeat)
      at_ := date_trunc('minute', p_at at time zone coalesce(current_setting('cron.timezone', true), 'GMT')) + interval '1 minute';
      jid := cron.schedule('index-fix', format('%s %s %s %s *', extract(minute from at_)::int, extract(hour from at_)::int,
                                                extract(day from at_)::int, extract(month from at_)::int),
                            format('reindex index concurrently %s', pick.idx));
      -- by name an existing job keeps its active flag: on again
      perform cron.alter_job(jid, active := true);
      insert into private.index_fixes (idx, started_at, rows, before_bytes, job_id) values (pick.idx, p_at, pick.rows, pick.bytes, jid);
    end if;
  end if;
  -- each index of the table: its size against its rows, and its last rebuild
  return (select coalesce(jsonb_agg(jsonb_build_object(
            'idx', s.idx, 'bytes', s.bytes, 'rows', s.rows, 'valid', s.indisvalid,
            'oversized', s.bytes > p_min_bytes and s.bytes > 4 * 40 * s.rows,
            'open', l.ended_at is null and l.id is not null,
            'last', case when l.id is not null then jsonb_build_object('started_at', l.started_at, 'ended_at', l.ended_at, 'ok', l.ok,
                      'before_bytes', l.before_bytes, 'after_bytes', l.after_bytes, 'message', l.message) end)
            order by s.idx), '[]')
            from (select x.indexrelid::regclass::text as idx, pg_relation_size(x.indexrelid) as bytes,
                         greatest(c.reltuples, st.n_live_tup, 0)::bigint as rows, x.indisvalid
                    from pg_index x join pg_class c on c.oid = x.indrelid
                    left join pg_stat_all_tables st on st.relid = x.indrelid
                   where x.indrelid = 'public.inverter_history'::regclass) s
            left join lateral (select * from private.index_fixes y where y.idx = s.idx order by y.id desc limit 1) l on true);
end $function$;
