-- SOLAR-711: a server error mails only for a repeat. A one-off network blip (a call that got "connection
-- reset" and the like, errors.ts isNetworkBlip) that clears on the next run no longer mails on its own:
-- noted blip = true and crashed = false, and E1 takes it only when it repeats (error_blip_repeats). The
-- daily summary still counts every one. 10 Dec 03:23-03:33 UTC history and plant-jobs failed 2 runs in a row,
-- then 1: no email now. Going back: error_mail_take and error_notes_add as 0430 and 0307 left them; drop
-- error_blip_repeats and the column.
begin;
set local lock_timeout = '5s';

alter table private.error_notes add column if not exists blip boolean not null default false;
-- in_run: noted by a background run (serve, errors.ts), so its repeats are counted in runs, not minutes
alter table private.error_notes add column if not exists in_run boolean not null default false;

CREATE OR REPLACE FUNCTION public.error_notes_add(p_notes jsonb)
 RETURNS void
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- every error the functions noted, counted before PostHog's hourly cap (SOLAR-682 E5)
  -- ref: the caller's own id for the note (PostHog's event id): a retried call counts once
  -- old_app: from a cached older copy of the web app (SOLAR-711): never mailed on its own
  -- blip: a network blip (SOLAR-711): mailed only when it repeats; in_run: a background run's
  insert into private.error_notes (fn, kind, n, crashed, old_app, blip, in_run, sample, ref)
  select left(coalesce(e->>'fn', '?'), 60), left(coalesce(e->>'kind', '?'), 200), greatest(coalesce((e->>'n')::int, 1), 1),
         coalesce((e->>'crashed')::boolean, false) and not coalesce((e->>'old_app')::boolean, false)
           and not coalesce((e->>'blip')::boolean, false),
         coalesce((e->>'old_app')::boolean, false), coalesce((e->>'blip')::boolean, false),
         coalesce((e->>'blip')::boolean, false) and coalesce((e->>'in_run')::boolean, false),
         left(e->>'sample', 300), left(e->>'ref', 100)
    from jsonb_array_elements(coalesce(p_notes, '[]')) e
  on conflict do nothing
$function$;

-- A network blip of p_fn's repeats between p_from and p_to (SOLAR-711):
-- - noted by a background run (p_in_run): the blip noted in 3 runs in a row of one task and shard of
--   p_fn (private.fn_runs), the last of them after p_from. A run "has" a note written while it ran or
--   just after (notes are sent as it ends), whatever the run answered: a caught blip answers 200.
--   Looks back a day, so a job that runs every few hours repeats too.
-- - noted by a request: the blip in 3 or more minutes within 10 minutes of each other
CREATE OR REPLACE FUNCTION private.error_blip_repeats(p_fn text, p_kind text, p_in_run boolean, p_from timestamp with time zone, p_to timestamp with time zone)
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  select case
    when p_in_run then
      exists (select 1
                from (select y.started_at, count(*) over w runs, count(*) filter (where y.blip) over w blips
                        from (select r.id, r.task, r.shard, r.started_at,
                                     exists (select 1 from private.error_notes e
                                              where e.fn = p_fn and e.kind = p_kind and e.blip and e.in_run
                                                and e.at >= r.started_at and e.at <= r.ended_at + interval '30 seconds') blip
                                from private.fn_runs r
                               where r.fn = p_fn and r.ended_at is not null
                                 and r.started_at > p_from - interval '1 day' and r.started_at <= p_to) y
                      window w as (partition by y.task, y.shard order by y.started_at, y.id rows between 2 preceding and current row)) x
               where x.started_at > p_from and x.runs = 3 and x.blips = 3)
    else
      exists (select 1
                from private.error_notes a
               where a.fn = p_fn and a.kind = p_kind and a.blip and not a.in_run and a.at > p_from and a.at <= p_to
                 and (select count(distinct date_trunc('minute', b.at)) from private.error_notes b
                       where b.fn = p_fn and b.kind = p_kind and b.blip and not b.in_run
                         and b.at >= a.at and b.at < a.at + interval '10 minutes' and b.at <= p_to) >= 3)
  end
$function$;
revoke all on function private.error_blip_repeats(text, text, boolean, timestamptz, timestamptz) from public, anon, authenticated;

-- E1: a network blip only when it repeats (SOLAR-711)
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

commit;
