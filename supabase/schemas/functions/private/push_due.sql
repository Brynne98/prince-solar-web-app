CREATE OR REPLACE FUNCTION private.push_due()
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- SOLAR-869: whether notify-push has anything to do this minute, so its cron job calls it only
  -- then. Each line is a step of public.msg_push_take, which the function runs; keep them in step.
  -- Due within 5 s counts: the call reaches the take a few seconds after this look, as the old
  -- every-minute call did
  -- 1. a lease that ran out
  select exists (select 1 from msg.push_sends s where s.status = 'sending' and s.claimed_until < now() + interval '5 seconds')
  -- 2 and 5. a queued send whose device went, whose event expired, or that is due
      or exists (select 1 from msg.push_sends s join msg.outbox o on o.id = s.outbox_id
                  where s.status = 'queued' and (s.sub_id is null or o.expires_at + private.push_grace(s.last_code) <= now() + interval '5 seconds'
                                                   or s.not_before <= now() + interval '5 seconds'))
  -- 3. a row with nothing left open, to settle
      or exists (select 1 from msg.outbox o
                  where o.channel = 'push' and o.status = 'queued' and o.claimed_until is not null
                    and not exists (select 1 from msg.push_sends s where s.outbox_id = o.id and s.status in ('queued', 'sending')))
  -- 4. a new row past its not_before that its guard does not hold back
      or exists (select 1 from msg.outbox o
                  where o.channel = 'push' and o.status = 'queued' and o.claimed_until is null and o.not_before <= now() + interval '5 seconds'
                    and msg.push_guard(o) is distinct from 'wait');
$function$;
