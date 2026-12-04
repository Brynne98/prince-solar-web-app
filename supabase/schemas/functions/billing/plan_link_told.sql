CREATE OR REPLACE FUNCTION billing.plan_link_told(p_account uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'billing', 'pg_temp'
AS $function$
begin
  perform billing.lock_account(p_account);
  if billing.try_open(p_account) then return; end if;      -- the payment decides what is said
  perform billing.plan_link_lapse(p_account);
  update billing.plan_links set told_at = clock_timestamp() where claimed_by = p_account and lapsed_at is not null and told_at is null;
end $function$;
