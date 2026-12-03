CREATE OR REPLACE FUNCTION billing.plan_link_end(p_account uuid, p_at timestamp with time zone, p_reason text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare l uuid;
begin
  perform billing.plan_link_lapse(p_account);
  update billing.plan_links set cancelled_at = p_at, cancel_reason = p_reason, start_error = null
   where claimed_by = p_account and started_at is null and cancelled_at is null and lapsed_at is null returning id into l;
  if not found then return; end if;
  perform billing.log_event(p_account, p_at, 'system', 'plan_link_end', null, jsonb_build_object('link', l), p_reason);
  if p_reason = 'given' and exists (select 1 from private.admins a where a.user_id = auth.uid()) then
    perform private.admin_note('link_end_given', l);
  end if;
end $function$;
