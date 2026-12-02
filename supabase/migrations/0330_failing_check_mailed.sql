-- SOLAR-758: each failing job check is mailed by name, whatever else is failing. Before, a failing
-- check reached admin@ only as a /fail beat to Better Stack, which opens one incident for all of them:
-- while one check failed, the next sent nothing. Now error_mail_take reads private.job_checks and mails
-- each failure once, through the error emails' own sender (error-alert). The heartbeat stays as the
-- dead-man signal, and fails when such an email has waited 15 minutes unsent (job-check).

begin;

CREATE OR REPLACE FUNCTION private.checks_due(p_at timestamp with time zone)
 RETURNS TABLE(name text, since timestamp with time zone, due_at timestamp with time zone, sample text)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- The failing checks whose failure admin@ has not been mailed. A failure is mailed once, however
  -- long it lasts. One that cleared and failed again is due an hour after its last email, if it still
  -- fails then, so a flapping check is at most one email an hour. error-mail is the email path's own
  -- check: the heartbeat says it, an email could not. 'first' (billing: account ids and payment
  -- references) stays out of the email; count says how many.
  select c.name, c.since, greatest(c.since, m.mailed_at + interval '1 hour'),
         left((select string_agg(d.key || ': ' || regexp_replace(d.value, '[^\s"''<>@]+@[^\s"''<>@]+\.[a-z]{2,}', '[email]', 'gi'), ', ')
                 from jsonb_each_text(case when jsonb_typeof(c.detail) = 'object' then c.detail - 'first' end) d), 300)
    from private.job_checks c
    left join private.error_mailed m on m.fn = 'check' and m.kind = c.name
   where c.failing and c.name <> 'error-mail'
     and (m.mailed_at is null or (m.mailed_at < c.since and m.mailed_at <= p_at - interval '1 hour'))
$function$;
revoke all on function private.checks_due(timestamptz) from public, anon, authenticated;

CREATE OR REPLACE FUNCTION public.error_mail_take(p_at timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  s private.error_mail_state;
  due jsonb;
  k uuid := gen_random_uuid();            -- a check email's own send key
  tz text := plants.market_tz();          -- the company's own clock (SAST today)
  day date := (p_at at time zone plants.market_tz())::date;
begin
  -- The error email due now, if any (SOLAR-682 E1-E6). It stays pending under its key until
  -- error_mail_done, so a failed send goes again next minute under the same key.
  insert into private.error_mail_state (id) values (true) on conflict do nothing;
  select * into s from private.error_mail_state where id for update;
  if s.pending is not null then return s.pending; end if;
  delete from private.error_notes where at < p_at - interval '8 days';

  -- job checks (SOLAR-758): each failing check is mailed by name at once, not after E4's wait: job-check
  -- saves every flip of a run together, so they share one email
  select jsonb_agg(jsonb_build_object('fn', 'check', 'kind', c.name, 'n', 1, 'first', c.since, 'last', c.since,
                                      'sample', c.sample) order by c.due_at, c.name)
    into due from private.checks_due(p_at) c;
  if due is not null then
    update private.error_mail_state
       set pending_key = 'err-check-' || k,
           pending = jsonb_build_object('key', 'err-check-' || k, 'what', 'alert', 'tz', tz, 'items', due)
     where id returning pending into s.pending;
    return s.pending;
  end if;

  -- E1: our own fault, 3 times in an hour or a failed job, not mailed in the last 24 h
  select jsonb_agg(jsonb_build_object('fn', x.fn, 'kind', x.kind, 'n', x.n, 'crashed', x.crashed,
                                      'first', x.first, 'last', x.last, 'sample', x.sample) order by x.first)
    into due
    from (select e.fn, e.kind, sum(e.n)::int n, bool_or(e.crashed) crashed, min(e.at) first, max(e.at) last, max(e.sample) sample
            from private.error_notes e
           -- an open burst keeps the hour before it opened, so what opened it stays due
           -- a cached older copy of the app's errors: in the summary only (SOLAR-711)
           where e.at > coalesce(s.window_start, p_at) - interval '1 hour' and e.at <= p_at and not private.error_outside(e.kind)
             and not e.old_app
             and not exists (select 1 from private.error_mailed m where m.fn = e.fn and m.kind = e.kind
                               and m.mailed_at > p_at - interval '24 hours')
           group by e.fn, e.kind
          having sum(e.n) >= 3 or bool_or(e.crashed)) x;

  if due is null and s.window_start is not null then
    update private.error_mail_state set window_start = null where id;
  elsif due is not null then
    -- E4: the first due error opens a 10-minute window; one email for all of it at its end
    if s.window_start is null then
      update private.error_mail_state set window_start = p_at where id;
    elsif p_at >= s.window_start + interval '10 minutes' then
      insert into private.error_mailed (fn, kind, mailed_at)
      select d->>'fn', d->>'kind', p_at from jsonb_array_elements(due) d
      on conflict (fn, kind) do update set mailed_at = excluded.mailed_at;
      update private.error_mail_state
         set window_start = null, pending_key = 'err-alert-' || extract(epoch from s.window_start)::bigint,
             pending = jsonb_build_object('key', 'err-alert-' || extract(epoch from s.window_start)::bigint,
                                          'what', 'alert', 'from', s.window_start, 'tz', tz, 'items', due)
       where id returning pending into s.pending;
      return s.pending;
    end if;
  end if;

  -- E6: the daily summary from 07:00 on the company's clock, only when there is something in it
  if (p_at at time zone tz)::time >= time '07:00' and s.summary_day is distinct from day then
    select jsonb_agg(jsonb_build_object('fn', x.fn, 'kind', x.kind, 'n', x.n, 'outside', private.error_outside(x.kind),
                                        'first', x.first, 'last', x.last) order by private.error_outside(x.kind), x.n desc)
      into due
      from (select e.fn, e.kind, sum(e.n)::int n, min(e.at) first, max(e.at) last
              from private.error_notes e where e.at > p_at - interval '24 hours' and e.at <= p_at
             group by e.fn, e.kind) x;
    update private.error_mail_state
       set summary_day = day,
           pending_key = case when due is not null then 'err-day-' || day end,
           pending = case when due is not null then jsonb_build_object('key', 'err-day-' || day, 'what', 'summary', 'tz', tz,
                                                                         'day', day, 'items', due) end
     where id returning pending into s.pending;
    return s.pending;
  end if;
  return null;
end $function$;

CREATE OR REPLACE FUNCTION public.error_mail_done(p_key text)
 RETURNS void
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- a check counts as mailed once its email went, so one that can't go shows as waiting (SOLAR-758)
  insert into private.error_mailed (fn, kind, mailed_at)
  -- cleared or failed anew while the email waited: only the failure it named is mailed, so the new one is due
  select 'check', i->>'kind', case when c.since = (i->>'first')::timestamptz then now() else (i->>'first')::timestamptz end
    from private.error_mail_state s cross join jsonb_array_elements(s.pending->'items') i
    left join private.job_checks c on c.name = i->>'kind'
   where s.id and s.pending_key = p_key and i->>'fn' = 'check'
  on conflict (fn, kind) do update set mailed_at = excluded.mailed_at;
  update private.error_mail_state set pending = null, pending_key = null where id and pending_key = p_key
$function$;

CREATE OR REPLACE FUNCTION public.job_check_inputs()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
declare
  d    date := (now() at time zone plants.market_tz())::date;
  m    private.job_check_mark;
  c    bigint; f bigint;
  jobs jsonb := '[]';
  fn_calls_state jsonb := '[]';
begin
  select x.calls, x.failed into c, f from plants.calls_on(d) x;
  select * into m from private.job_check_mark for update;
  insert into private.job_check_mark as t values (true, now(), d, c, f)
    on conflict (id) do update set at = excluded.at, day = excluded.day, calls = excluded.calls, failed = excluded.failed;

  if to_regclass('cron.job') is not null then
    with starts as (                                                     -- 0234
      select r.jobid, max(r.start_time) as last_start from cron.job_run_details r group by r.jobid
    ), ends as (                                                         -- 0234; the last two (0306)
      select r.jobid, r.status, r.end_time, r.return_message,
             row_number() over (partition by r.jobid order by r.start_time desc) as rn
        from cron.job_run_details r
       where r.status in ('succeeded', 'failed')
    )
    select coalesce(jsonb_agg(jsonb_build_object(
             'job', j.jobname, 'schedule', j.schedule, 'active', j.active,
             'last_start', s.last_start,                                 -- 0234
             'last_status', l.status,
             'prev_status', p.status,                                    -- 0306: a job fails on two runs in a row
             'last_end', l.end_time,
             'message', left(regexp_replace(coalesce(l.return_message, ''), '[^\s"''<>@]+@[^\s"''<>@]+\.[a-z]{2,}', '[email]', 'gi'), 200))
             order by j.jobname), '[]')
      into jobs
      from cron.job j
      left join starts s on s.jobid = j.jobid                            -- 0234
      left join ends l on l.jobid = j.jobid and l.rn = 1                 -- 0234
      left join ends p on p.jobid = j.jobid and p.rn = 2;
  end if;

  delete from private.fn_calls where at < now() - interval '2 days';
  if to_regclass('net._http_response') is not null then
    fn_calls_state := private.fn_call_states();
  end if;

  return jsonb_build_object(
    'now', now(),
    'shards', (select coalesce(jsonb_agg(jsonb_build_object('shard', s.shard,
                 'last_at', plants.run_last_at(s.shard, d - 1))
                 order by s.shard), '[]')
                 from private.poll_shards() s),
    'jobs', jobs,
    'calls', fn_calls_state,
    'vendor', jsonb_build_object(
      'calls', case when m.day = d then c - m.calls else c end,
      'failed', case when m.day = d then f - m.failed else f end,
      'since', m.at),
    -- kinds with no msg.kinds row for a channel (SOLAR-672): msg.route_event leaves their email
    -- 'queued' and an alert's pop-up unhandled (pushed_at null), and nothing sends them. Rows
    -- over a day (email) or an hour (pop-up) old drop out, so a kind set up again clears.
    'unset_kinds', (select coalesce(jsonb_agg(jsonb_build_object('channel', u.channel, 'kind', u.kind,
                      'waiting', u.waiting, 'oldest', u.oldest) order by u.channel, u.kind), '[]')
                      from (select 'email' as channel, q.kind, count(*) as waiting, min(q.due_at) as oldest
                              from public.email_queue q
                             where q.status = 'queued' and q.due_at <= now() - interval '10 minutes'
                               and q.due_at > now() - interval '1 day'
                             group by q.kind
                            union all
                            select 'push', q.kind, count(*), min(q.created_at)
                              from public.email_queue q
                             where q.pushed_at is null and q.user_id is not null and private.is_alert(q.kind)
                               and q.created_at > now() - interval '1 hour' and q.created_at <= now() - interval '5 minutes'
                             group by q.kind) u),
    -- reader groups called again by reader_watch in the last hour (SOLAR-690)
    'reader_recalls', (select count(*) from private.reader_starts r where r.recalled_at > now() - interval '1 hour'),
    -- the check longest due for its email and not sent (SOLAR-758); error-alert mails every minute
    'mail_due', (select min(due_at) from private.checks_due(now())),
    'checks', (select coalesce(jsonb_object_agg(name, jsonb_build_object('failing', failing, 'since', since)), '{}')
                 from private.job_checks));
end $function$;

CREATE OR REPLACE FUNCTION public.job_check_save(p_changes jsonb)
 RETURNS void
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
  insert into private.job_checks as t (name, failing, since, detail)
  select x.name, x.failing, now(), x.detail
    from jsonb_to_recordset(coalesce(p_changes, '[]')) as x(name text, failing boolean, detail jsonb)
   where x.name is not null and x.failing is not null
  on conflict (name) do update set failing = excluded.failing, since = excluded.since, detail = excluded.detail
  -- two runs at once both see the flip: the second must not make it a new failure (SOLAR-758)
  where t.failing is distinct from excluded.failing;
$function$;

commit;
