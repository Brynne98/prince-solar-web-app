CREATE OR REPLACE FUNCTION public.api_account_state()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare acc uuid := billing.account_of(auth.uid());
begin
  -- a sign-up link's plan not started yet: its plants may have come since (0346)
  perform billing.plan_link_start(acc);
  return billing.screen_state(acc) || jsonb_build_object('plan_link', billing.plan_link_of(acc), 'plan_link_over', billing.plan_link_over(acc));
end $function$;
