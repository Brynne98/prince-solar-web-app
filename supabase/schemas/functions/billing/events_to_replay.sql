CREATE OR REPLACE FUNCTION billing.events_to_replay(p_at timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO 'billing', 'pg_temp'
AS $function$
  -- stored notices that never finished, an hour on (the provider's own retries come first), for
  -- the daily job to handle again: a lost dispute or refund is not left to the provider giving up
  select coalesce(jsonb_agg(jsonb_build_object('id', e.id, 'payload', e.payload) order by e.id), '[]')
    from (select id, payload from billing.payment_events
           where processed_at is null and payload is not null
             and received_at <= p_at - interval '1 hour' and received_at > p_at - interval '30 days'
           order by id limit 50) e
$function$;
