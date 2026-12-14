CREATE OR REPLACE FUNCTION billing.refund_pending_since()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'pg_temp'
AS $function$
begin
  -- A repeated notice must not restart the 48-hour clock. For rows already
  -- pending before this migration the last update is a conservative bound.
  new.pending_since := case
    when new.status <> 'pending' then null
    when tg_op = 'UPDATE' and old.status = 'pending' then coalesce(old.pending_since, old.updated_at)
    else new.updated_at end;
  return new;
end $function$;
