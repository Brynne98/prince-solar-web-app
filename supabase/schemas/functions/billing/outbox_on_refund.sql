CREATE OR REPLACE FUNCTION billing.outbox_on_refund()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'billing', 'pg_temp'
AS $function$
begin
  if new.status = 'processed' and (tg_op = 'INSERT' or old.status is distinct from 'processed')
     and new.reason not in ('card_check', 'reversed', 'unknown_account') then
    -- a hand refund's email waits 15 minutes: a yearly plan ended early is refunded first, then ended, and
    -- the email names the end only once end_sub has run (SOLAR-831)
    perform billing.outbox_put(new.account, 'refund', null, new.id::text, 'refund:' || new.id,
                               new.updated_at + case when new.reason = 'manual' then interval '15 minutes' else interval '0' end,
                               null, new.updated_at);
  end if;
  return null;
end $function$;
