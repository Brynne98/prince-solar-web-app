CREATE OR REPLACE FUNCTION billing.record_refund_event(p_reference text, p_status text, p_provider_id text, p_amount integer, p_reason text, p_at timestamp with time zone DEFAULT now(), p_provider_ref text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare
  st text := case lower(p_status) when 'processed' then 'processed' when 'failed' then 'failed'
                                  when 'needs-attention' then 'failed' else 'pending' end;
  r billing.refunds;
  att billing.payment_attempts;
  acc uuid;
begin
  select i.account into acc from billing.payment_attempts pa join billing.invoices i on i.id = pa.invoice where pa.reference = p_reference;
  if acc is not null then perform billing.lock_account(acc); end if;   -- lock order: account first
  -- a late notice of a try that failed and was sent again
  select * into r from billing.refunds where p_provider_id = any(failed_ids);
  if found then return to_jsonb(r); end if;
  -- events arrive out of order: processed is final, and a late pending does not undo failed
  update billing.refunds
     set status = case when status = 'processed' or (st = 'pending' and status in ('failed', 'sending'))
                            or (st = 'failed' and status = 'closed') then status
                       -- the bank took money back too: the job asks what went, then settles both (refund_checked)
                       when st = 'processed' and bank_back <> '{}' then 'pending' else st end,
         provider_refund_id = case when provider_refund_id = p_provider_ref then coalesce(p_provider_id, p_provider_ref)
                                   else coalesce(provider_refund_id, p_provider_id, p_provider_ref) end,
         amount_minor = coalesce(amount_minor, p_amount),
         last_error = case when st = 'failed' and status not in ('processed', 'closed') then p_reason else last_error end,
         next_try_at = case when status = 'processed' or (st = 'failed' and status = 'closed') then null
                            -- 10 minutes: the check that mails it runs every 5 (SOLAR-759)
                            when st = 'failed' and reason <> 'manual' then p_at + interval '10 minutes'
                            when st = 'pending' and status in ('failed', 'sending') then next_try_at else null end,
         updated_at = p_at
   where (p_provider_id is not null and provider_refund_id = p_provider_id)
      -- told by its reference before its id: the same refund
      or (p_provider_ref is not null and provider_refund_id = p_provider_ref)
      or (reference = p_reference and reason <> 'manual' and (provider_refund_id is null or p_provider_id is null)
          and not exists (select 1 from billing.refunds x where x.provider_refund_id = coalesce(p_provider_id, p_provider_ref))
          -- one not sent while its payment is disputed: it can be the dispute's own money back
          and (status = 'pending' or not exists (select 1 from billing.payment_attempts pa where pa.id = refunds.attempt and pa.dispute_status is not null))
          -- a part refund made by hand is not ours: ours is the whole payment, or the rest
          and (p_amount is null
               or case when reason in ('wrong_amount', 'unknown_account') then status in ('sending', 'pending')
                       else p_amount = coalesce(amount_minor, (select pa.amount_minor from billing.payment_attempts pa where pa.id = refunds.attempt), p_amount) end))
  returning * into r;
  if found then return to_jsonb(r); end if;
  select * into att from billing.payment_attempts where reference = p_reference;
  select i.account into acc from billing.invoices i where i.id = att.invoice;
  insert into billing.refunds (attempt, reference, account, amount_minor, currency, reason, status, last_error,
                               provider_refund_id, created_at, updated_at)
  values (att.id, p_reference, acc, p_amount, att.currency, 'manual', st, case when st = 'failed' then p_reason end,
          coalesce(p_provider_id, p_provider_ref), p_at, p_at)
  returning * into r;
  return to_jsonb(r);
end $function$;
