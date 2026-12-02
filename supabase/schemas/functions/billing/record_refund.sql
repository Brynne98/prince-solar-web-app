CREATE OR REPLACE FUNCTION billing.record_refund(p_refund uuid, p_error text, p_provider_id text, p_at timestamp with time zone DEFAULT now(), p_try integer DEFAULT NULL::integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare r billing.refunds;
begin
  -- p_try: the claim's own try, so an answer that comes after another claim changes nothing.
  -- Refused or no answer: failed, and the card service is asked before it is sent again (claim_refund). The
  -- claim then runs out on its own, so nothing is sent while the lost request may still be on its way.
  -- The card service's notice that this refund failed can come before its answer is recorded: that stands.
  select * into r from billing.refunds where id = p_refund for update;
  if r.status = 'failed' and p_error is null and r.provider_refund_id = p_provider_id then
    update billing.refunds set claimed_until = null where id = p_refund returning * into r;
    return to_jsonb(r);
  end if;
  update billing.refunds
     set status = case when p_error is null then 'pending' else 'failed' end,
         last_error = p_error,
         provider_refund_id = case when exists (select 1 from billing.refunds x where x.provider_refund_id = p_provider_id and x.id <> p_refund)
                                   then provider_refund_id else coalesce(p_provider_id, provider_refund_id) end,
         claimed_until = case when p_error is null then null else claimed_until end,
         next_try_at = case when p_error is null then null else p_at + interval '1 hour' end,
         updated_at = p_at
   where id = p_refund and status in ('due', 'sending', 'failed') and (p_try is null or tries = p_try)
  returning * into r;
  return to_jsonb(r);
end $function$;
