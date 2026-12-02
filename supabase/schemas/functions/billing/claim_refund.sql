CREATE OR REPLACE FUNCTION billing.claim_refund(p_refund uuid, p_at timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare r billing.refunds; ask boolean;
begin
  -- The one claim every refund request takes just before it goes (SOLAR-765): at once or from the
  -- daily job. Null: another request holds it, or nothing is left to send. The row is locked first
  -- and judged after, so of two at once the second sees the first's claim.
  select * into r from billing.refunds where id = p_refund for update;
  if not found or not billing.refund_sendable(r, p_at) then return null; end if;
  -- tried before, disputed, or some of it went back by hand: the card service is asked what it holds first
  ask := r.status <> 'due' or r.tries > 0 or r.bank_back <> '{}'
      or exists (select 1 from billing.payment_attempts pa where pa.id = r.attempt and pa.dispute_status is not null)
      or exists (select 1 from billing.refunds x where x.reference = r.reference and x.reason = 'manual');
  update billing.refunds set status = 'sending', claimed_until = p_at + interval '10 minutes', tries = tries + 1, updated_at = p_at
   where id = r.id returning * into r;
  return jsonb_build_object('refund', r.id, 'reference', r.reference, 'amount_minor', r.amount_minor, 'try', r.tries, 'ask', ask);
end $function$;
