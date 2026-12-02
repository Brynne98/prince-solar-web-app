CREATE OR REPLACE FUNCTION billing.refund_checked(p_refund uuid, p_try integer, p_paid bigint, p_listed jsonb, p_at timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare
  r billing.refunds;
  back bigint;
  stuck boolean;
  done boolean;
  mine record;
begin
  -- What the card service holds for the payment (paid: the sum; listed: its refunds, {id, amount, status}).
  -- Ours is always the whole payment or the rest, so what is not on its way back is what to send:
  -- {send}. None left: ours went (or it all went by hand); recorded, {} back, nothing is sent.
  select * into r from billing.refunds where id = p_refund for update;
  if not found or r.status <> 'sending' or r.tries <> p_try then return '{}'; end if;
  -- only a failed refund's money stays here; needs-attention still goes out once its details are in
  select coalesce(sum(x.amount), 0), coalesce(bool_or(x.status = 'needs-attention'), false),
         coalesce(bool_and(x.status = 'processed'), true) into back, stuck, done from jsonb_to_recordset(p_listed) x(amount bigint, status text) where x.status <> 'failed';
  if back < p_paid then
    update billing.refunds set amount_minor = p_paid - back, provider_refund_id = null,
                               failed_ids = array(select x.id from jsonb_to_recordset(p_listed) x(id text, status text) where x.status = 'failed'
                                 and not exists (select 1 from billing.refunds o where o.provider_refund_id = x.id and o.id <> r.id))
     where id = r.id;
    return jsonb_build_object('send', p_paid - back);
  end if;
  select x.* into mine from jsonb_to_recordset(p_listed) x(id text, amount bigint, status text)
   where x.status <> 'failed'
     and not exists (select 1 from billing.refunds o where o.provider_refund_id = x.id and o.id <> r.id)
   order by (x.id = r.provider_refund_id) desc nulls last, x.id::bigint desc limit 1;
  update billing.refunds
     -- any part of it that needs attention keeps it open (alerted); all by hand but not all there yet: asked again
     set status = case when stuck then 'failed' when mine.id is null and not done then 'due'
                       when mine.id is null or mine.status = 'processed' then 'processed' else 'pending' end,
         last_error = case when stuck then 'needs attention at the card service' when mine.id is null then 'refunded by hand' end,
         provider_refund_id = coalesce(mine.id, provider_refund_id), amount_minor = coalesce(mine.amount, amount_minor),
         claimed_until = null, next_try_at = case when stuck or (mine.id is null and not done) then p_at + interval '1 hour' end, updated_at = p_at
   where id = r.id;
  return '{}';
end $function$;
