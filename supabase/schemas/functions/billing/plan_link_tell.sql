CREATE OR REPLACE FUNCTION billing.plan_link_tell(p_account uuid)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  if not exists (select 1 from billing.plan_links l where l.claimed_by = p_account and l.started_at is null and l.cancelled_at is null
                    and l.told_at is null and l.expires_at <= clock_timestamp()) then return false; end if;
  perform billing.lock_account(p_account);
  perform billing.plan_link_lapse(p_account);
  update billing.plan_links set told_at = clock_timestamp() where claimed_by = p_account and lapsed_at is not null and told_at is null;
  -- nothing to say to someone with another link or a plan since
  return found and not billing.plan_link_waiting(p_account)
     and (billing.account_status(p_account, now())).state not in ('active', 'past_due');
end $function$;
