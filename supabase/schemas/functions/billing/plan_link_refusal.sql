CREATE OR REPLACE FUNCTION billing.plan_link_refusal(p_account uuid, p_link billing.plan_links)
 RETURNS text
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'billing', 'pg_temp'
AS $function$
begin
  if billing.ever_paid(p_account) then return 'paid'; end if;
  if exists (select 1 from billing.grants g where g.account = p_account and (g.ends_at is null or g.ends_at > now())) then return 'has_plan'; end if;
  if billing.plan_link_waiting(p_account) then return 'has_link'; end if;
  perform billing.given_plan(p_account, 'give', billing.given_end(p_account, p_link.months), p_link.places, 'sign-up link', true,
    p_actor => 'plan_link');                -- more plants chosen than it gives: they are asked to choose after (must_choose)
  return null;
exception when sqlstate '22023' then
  return case when sqlerrm = 'a payment is in progress' then 'payment_open'
              when sqlerrm = 'a paid plan is running' then 'has_plan'     -- booked, its first charge not paid
              else 'refused' end;
end $function$;
