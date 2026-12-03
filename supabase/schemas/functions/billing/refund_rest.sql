CREATE OR REPLACE FUNCTION billing.refund_rest(p_att billing.payment_attempts, p_account uuid, p_reason text, p_at timestamp with time zone)
 RETURNS uuid
 LANGUAGE plpgsql
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare rid uuid; left_minor bigint;
begin
  -- The refund a payment is owed; null when there is nothing to send. A refund of ours already on
  -- record for this try is the one (one made by hand is not: the rest goes back too): never a
  -- second, and no refund id back, so the caller sends nothing (one still owed goes with the
  -- daily job's refunds)
  rid := case when not exists (select 1 from billing.refunds rf where rf.attempt = p_att.id and rf.reason <> 'manual')
              then billing.refund_due(p_att.id, p_att.reference, p_account, p_att.currency, p_reason, p_at) end;
  -- what a hand refund already sent back is not asked for twice: the rest, or nothing
  left_minor := p_att.amount_minor - (select coalesce(sum(rf.amount_minor), 0) from billing.refunds rf
                                       where rf.attempt = p_att.id and rf.reason = 'manual' and rf.status <> 'failed');
  -- (another sum was taken than asked: left whole, the claim asks the card service what is left)
  if rid is not null and p_reason <> 'wrong_amount' and left_minor < p_att.amount_minor then
    if left_minor > 0 then
      update billing.refunds set amount_minor = left_minor where id = rid and status = 'due';
    -- not all of it there yet: left due, the claim asks the card service
    -- (disputed: what reads as by hand can be the bank's)
    elsif p_att.dispute_status is null
          and not exists (select 1 from billing.refunds rf where rf.attempt = p_att.id and rf.reason = 'manual' and rf.status = 'pending') then
      update billing.refunds set status = 'processed', last_error = 'refunded by hand', updated_at = p_at
       where id = rid and status = 'due';
      rid := null;
    end if;
  end if;
  return rid;
end $function$;
