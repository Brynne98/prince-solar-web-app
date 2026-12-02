CREATE OR REPLACE FUNCTION billing.refund_due(p_attempt uuid, p_reference text, p_account uuid, p_currency text, p_reason text, p_at timestamp with time zone)
 RETURNS uuid
 LANGUAGE plpgsql
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare rid uuid; e record;
begin
  insert into billing.refunds (attempt, reference, account, currency, reason, status, created_at, updated_at)
  values (p_attempt, p_reference, p_account, p_currency, p_reason, 'due', p_at, p_at)
  on conflict (reference) where reason <> 'manual' do nothing
  returning refunds.id into rid;
  -- a payment of no account we hold: a dispute told before it was owed back found nothing to keep it on
  if rid is not null and p_attempt is null then
    for e in select * from billing.payment_events pe where pe.event_type like 'charge.dispute.%'
                and pe.payload->'data'->'transaction'->>'reference' = p_reference order by pe.id loop
      perform billing.record_dispute(p_reference, e.event_type, e.status,
        e.event_type = 'charge.dispute.resolve' and (e.payload->'data'->>'status' = 'lost' or e.payload->'data'->>'resolution' = 'merchant-accepted'
          or coalesce((e.payload->'data'->>'refund_amount')::numeric, 0) > 0),
        nullif((e.payload->'data'->>'refund_amount')::numeric, 0)::int, p_at, e.payload->'data'->>'id');
    end loop;
  end if;
  if rid is null then select r.id into rid from billing.refunds r where r.reference = p_reference and r.reason <> 'manual'; end if;
  return rid;
end $function$;
