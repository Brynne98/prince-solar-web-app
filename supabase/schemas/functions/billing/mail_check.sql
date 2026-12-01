CREATE OR REPLACE FUNCTION billing.mail_check(q email_queue, p_at timestamp with time zone)
 RETURNS text
 LANGUAGE plpgsql
 STABLE
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare o billing.mail := billing.mail_of(q);
begin
  -- 'wait': held, not dropped (msg.email_guard). Before the switch nothing goes.
  if not billing.is_live() then return 'wait'; end if;
  -- a renewal paid before the cutoff may still be answered (0248)
  if o.key = 'plan_ended' and billing.plan_ended_held(o.account, o.ref, p_at) then return 'wait'; end if;
  if o.key = 'payment_reminder'                                                              -- 0276
     and (select c.stop is null and c.wait is not null from billing.payment_reminder_check(o.account, o.invoice, p_at) c) then
    return 'wait';
  end if;
  return billing.outbox_guard(o, p_at);
end $function$;
