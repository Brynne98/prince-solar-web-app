CREATE OR REPLACE FUNCTION public.api_choose_plants(p_plants bigint[])
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare acc uuid := billing.account_of(auth.uid());
begin
  -- 0346: a sign-up link's plan first, not the free week. Every plant this call locks, once and in order, before
  -- the start locks the chosen ones
  if billing.plan_link_waiting(acc) then
    perform billing.lock_account(acc);
    perform billing.lock_plants(coalesce(p_plants, '{}') || array(select plant from billing.seats where account = acc and closed_at is null));
    perform billing.plan_link_start(acc);
  end if;
  perform billing.set_chosen_plants(acc, p_plants);
  return billing.screen_state(acc);
end $function$;
