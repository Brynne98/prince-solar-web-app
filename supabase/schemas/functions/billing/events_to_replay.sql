CREATE OR REPLACE FUNCTION billing.events_to_replay(p_at timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE sql
 SET search_path TO 'billing', 'pg_temp'
AS $function$
  -- stored notices that never finished, an hour on (the provider's own retries come first), for
  -- the daily job to handle again: a lost dispute or refund is not left to the provider giving up.
  -- The least-tried first, and each handed out counts a try, so a few that always fail never
  -- keep the rest waiting.
  with picked as (
    select id from billing.payment_events
     where processed_at is null and payload is not null
       and received_at <= p_at - interval '1 hour' and received_at > p_at - interval '30 days'
     order by tries, id limit 50
       for update skip locked
  ), bumped as (
    update billing.payment_events e set tries = e.tries + 1 from picked where e.id = picked.id
    returning e.id, e.payload, e.tries
  )
  select coalesce(jsonb_agg(jsonb_build_object('id', id, 'payload', payload) order by tries, id), '[]') from bumped
$function$;
