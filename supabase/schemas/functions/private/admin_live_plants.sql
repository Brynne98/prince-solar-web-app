CREATE OR REPLACE FUNCTION private.admin_live_plants()
 RETURNS TABLE(plant bigint, user_id uuid, chosen_at timestamp with time zone)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- plants read now for an account that is no test user's; a shared plant once, for the first that chose it
  with seat as (
    select se.account, se.plant, se.chosen_at, a.user_id from billing.seats se join billing.accounts a on a.id = se.account
     where se.closed_at is null and se.chosen_at <= now() and not private.history_deleting(se.plant)
       and not exists (select 1 from private.test_users t where t.user_id = a.user_id)
  )
  select distinct on (se.plant) se.plant, se.user_id, se.chosen_at
    from seat se
    join billing.accounts_live(array(select distinct s.account from seat s), now()) l
      on l.account = se.account and l.live and not l.must_choose
   where billing.has_route(se.account, se.plant, true)
   order by se.plant, se.chosen_at, se.account
$function$;
