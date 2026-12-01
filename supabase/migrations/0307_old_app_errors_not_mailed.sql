-- SOLAR-711: an error from a cached older copy of the web app is counted, never mailed on its own.
-- The web app sends its release (x-app-version) with each call to our functions; errors.ts marks a
-- crash from a signed-in call of another release, error-alert a PostHog issue whose app_version is
-- older. Such notes are in the daily summary only. Also gone: uptime_health, read only by the
-- health function Better Stack called (its monitor now watches the app's page; the job_check
-- heartbeat covers the backend).

begin;

alter table private.error_notes add column if not exists old_app boolean not null default false;

CREATE OR REPLACE FUNCTION public.error_notes_add(p_notes jsonb)
 RETURNS void
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- every error the functions noted, counted before PostHog's hourly cap (SOLAR-682 E5)
  -- ref: the caller's own id for the note (PostHog's event id): a retried call counts once
  -- old_app: from a cached older copy of the web app (SOLAR-711): never mailed on its own
  insert into private.error_notes (fn, kind, n, crashed, old_app, sample, ref)
  select left(coalesce(e->>'fn', '?'), 60), left(coalesce(e->>'kind', '?'), 200), greatest(coalesce((e->>'n')::int, 1), 1),
         coalesce((e->>'crashed')::boolean, false) and not coalesce((e->>'old_app')::boolean, false),
         coalesce((e->>'old_app')::boolean, false), left(e->>'sample', 300), left(e->>'ref', 100)
    from jsonb_array_elements(coalesce(p_notes, '[]')) e
  on conflict do nothing
$function$;;

CREATE OR REPLACE FUNCTION public.error_mail_take(p_at timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  s private.error_mail_state;
  due jsonb;
  tz text := plants.market_tz();          -- the company's own clock (SAST today)
  day date := (p_at at time zone plants.market_tz())::date;
begin
  -- The error email due now, if any (SOLAR-682 E1-E6). It stays pending under its key until
  -- error_mail_done, so a failed send goes again next minute under the same key.
  insert into private.error_mail_state (id) values (true) on conflict do nothing;
  select * into s from private.error_mail_state where id for update;
  if s.pending is not null then return s.pending; end if;
  delete from private.error_notes where at < p_at - interval '8 days';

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
end $function$;;

drop function if exists public.uptime_health();

commit;
