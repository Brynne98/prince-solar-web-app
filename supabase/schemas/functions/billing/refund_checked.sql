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
  bank bigint;     -- what the bank took back (record_dispute)
  att billing.payment_attempts;
  inv billing.invoices;
  tagged bigint;   -- the list's refunds made by a dispute
  mine record;
begin
  -- What the card service holds for the payment (paid: the sum; listed: its refunds, {id, amount, status, dispute}).
  -- Ours is always the whole payment or the rest, so what is not on its way back is what to send:
  -- {send}. None left: ours went (or it all went by hand); recorded, {} back, nothing is sent.
  perform billing.lock_account(rf.account) from billing.refunds rf where rf.id = p_refund and rf.account is not null;   -- lock order: account first
  select * into r from billing.refunds where id = p_refund for update;
  if not found or r.status <> 'sending' or r.tries <> p_try then return '{}'; end if;
  -- only a failed refund's money stays here; needs-attention still goes out once its details are in
  select coalesce(sum(x.amount) filter (where x.dispute is not true), 0),
         coalesce(sum(x.amount) filter (where x.dispute), 0), coalesce(bool_or(x.status = 'needs-attention'), false),
         coalesce(bool_and(x.status = 'processed'), true) into back, tagged, stuck, done
    from jsonb_to_recordset(p_listed) x(amount bigint, status text, dispute boolean) where x.status <> 'failed';
  -- a dispute opened while the card service was asked: back to waiting
  if billing.refund_held(r) then
    update billing.refunds set status = case when provider_refund_id is null then 'due' else 'pending' end, claimed_until = null, updated_at = p_at where id = r.id;
    return '{}';
  end if;
  bank := (select coalesce(sum(v::bigint), 0) from jsonb_each_text(r.bank_back) e(k, v));
  -- money a dispute took that no notice told us of: nothing is sent on it
  if tagged > bank + (select coalesce(sum(i.amount_minor), 0) from billing.invoices i
                       where i.kind = 'owed' and i.period_key like 'owed:' || r.attempt || ':%') then
    update billing.refunds set status = 'failed', last_error = 'a dispute took money back with no notice', claimed_until = null,
                               next_try_at = p_at + interval '1 hour', updated_at = p_at where id = r.id;
    return '{}';
  end if;
  if back + bank < p_paid then
    update billing.refunds set amount_minor = p_paid - back - bank, provider_refund_id = null,
                               failed_ids = array(select x.id from jsonb_to_recordset(p_listed) x(id text, status text) where x.status = 'failed'
                                 and not exists (select 1 from billing.refunds o where o.provider_refund_id = x.id and o.id <> r.id))
     where id = r.id;
    return jsonb_build_object('send', p_paid - back - bank);
  end if;
  select x.* into mine from jsonb_to_recordset(p_listed) x(id text, amount bigint, status text, dispute boolean)
   where x.status <> 'failed' and x.dispute is not true
     and not exists (select 1 from billing.refunds o where o.provider_refund_id = x.id and o.id <> r.id)
   order by (x.id = r.provider_refund_id) desc nulls last, x.id::bigint desc limit 1;
  update billing.refunds
     -- any part of it that needs attention keeps it open (alerted); all by hand but not all there yet: asked again
     set status = case when stuck then 'failed' when mine.id is null and not done then 'due'
                       when mine.id is null and back < p_paid then 'closed'
                       when bank > 0 and not done then 'pending'
                       when mine.id is null or mine.status = 'processed' then 'processed' else 'pending' end,
         last_error = case when stuck then 'needs attention at the card service' when mine.id is null and back < p_paid then 'paid back by the bank' when mine.id is null then 'refunded by hand' end,
         provider_refund_id = coalesce(mine.id, provider_refund_id), amount_minor = coalesce(mine.amount, amount_minor),
         claimed_until = null, next_try_at = case when stuck or (mine.id is null and not done) or (bank > 0 and (not done or mine.status <> 'processed')) then p_at + interval '1 hour' end, updated_at = p_at
   where id = r.id returning * into r;
  -- it went out after all and the bank took money back too: what went over the payment is owed, once
  if r.status = 'processed' and bank > 0 and back + bank > p_paid then
    select * into att from billing.payment_attempts where id = r.attempt;
    select * into inv from billing.invoices where id = att.invoice;
    if found then perform billing.money_back(att, inv, least(bank, back + bank - p_paid)::int, 'dispute_lost', 'refund:' || r.id, p_at); end if;
  end if;
  return '{}';
end $function$;
