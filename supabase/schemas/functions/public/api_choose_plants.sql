CREATE OR REPLACE FUNCTION public.api_choose_plants(p_plants bigint[])
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare acc uuid := billing.account_of(auth.uid());
begin
  perform billing.plan_link_start(acc);       -- 0346: a sign-up link's plan first, not the free week
  perform billing.set_chosen_plants(acc, p_plants);
  return billing.screen_state(acc);
end $function$;
