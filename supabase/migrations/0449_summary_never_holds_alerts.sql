-- SOLAR-942: the daily error summary waits in its own slot (error_mail_state.summary), after any alert.
-- Before, it took the one pending slot: a summary whose send kept failing (a 5xx, a network fault)
-- came first every minute, so no alert or failing check could go, and an outage that started then
-- dropped out of E1's 1-hour look-back before it was ever mailed. Now take hands out a pending
-- alert, then checks, then E1, and only then the waiting summary; done clears whichever slot has
-- the key. The summary keeps its key (err-day-<day>), so a retry never sends it twice.
-- Going back: error_mail_take and error_mail_done as 0445 and 0331 left them; a waiting summary moved
-- back into pending only if pending is empty (never over an alert: its error_mailed row is already
-- written), else dropped with summary_day set back a day so E6 builds it again; then the column dropped.
begin;
set local lock_timeout = '5s';

alter table private.error_mail_state add column if not exists summary jsonb;
-- a summary waiting now moves to its own slot
update private.error_mail_state set summary = pending, pending = null, pending_key = null
 where id and pending->>'what' = 'summary';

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
  -- error_mail_done, so a failed send goes again next minute under the same key. The daily summary
  -- waits in its own slot, after any alert: one failing to send never holds an alert back (SOLAR-942).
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
             -- statement timeouts: mailed by the capacity:slow check (SOLAR-870), in the summary too (what
             -- failed because of one is not noted again: errors.ts isStatementTimeout)
             and e.kind <> 'statement_timeout'
             -- a network blip (SOLAR-711): only when it repeats, judged once per function, kind and source
             and (not e.blip or (e.fn, e.kind, e.in_run) in (
                   select b.fn, b.kind, b.in_run from private.error_notes b
                    where b.blip and b.at > coalesce(s.window_start, p_at) - interval '1 hour' and b.at <= p_at
                    group by b.fn, b.kind, b.in_run
                   having private.error_blip_repeats(b.fn, b.kind, b.in_run, coalesce(s.window_start, p_at) - interval '1 hour', p_at)))
             and not exists (select 1 from private.error_mailed m where m.fn = e.fn and m.kind = e.kind
                               and m.mailed_at > p_at - interval '24 hours')
           group by e.fn, e.kind
          having sum(e.n) >= 3 or bool_or(e.crashed) or bool_or(e.blip)) x;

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

  -- a summary that has not gone yet: again, now that no alert is due
  if s.summary is not null then return s.summary; end if;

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
           summary = case when due is not null then jsonb_build_object('key', 'err-day-' || day, 'what', 'summary', 'tz', tz,
                                                                         'day', day, 'items', due) end
     where id returning summary into s.summary;
    return s.summary;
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
  update private.error_mail_state set pending = null, pending_key = null where id and pending_key = p_key;
  -- the daily summary's own slot (SOLAR-942)
  update private.error_mail_state set summary = null where id and summary->>'key' = p_key
$function$;

commit;
