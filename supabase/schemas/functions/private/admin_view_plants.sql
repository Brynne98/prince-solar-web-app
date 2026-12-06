CREATE OR REPLACE FUNCTION private.admin_view_plants(p_plant bigint DEFAULT NULL::bigint)
 RETURNS TABLE(plant bigint, user_id uuid)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  if not exists (select 1 from private.admins ad where ad.user_id = auth.uid()) then return; end if;
  if p_plant is not null then
    return query
      select se.plant, a.user_id
        from billing.seats se
        join billing.accounts a on a.id = se.account
        join auth.users u on u.id = a.user_id
        join plants.plant_info i on i.id = se.plant
       where se.plant = p_plant and se.closed_at is null and a.user_id <> auth.uid() and i.brand <> 'mock'
         and not exists (select 1 from private.test_users t where t.user_id = a.user_id)
         and (select st.state in ('trialing', 'active', 'past_due') and not st.must_choose
                from billing.account_status(a.id, now()) st)
         and exists (select 1 from private.readable_seats(a.user_id) r where r.plant = se.plant and r.account = a.id)
       order by se.chosen_at, a.user_id
       limit 1;
    return;
  end if;
  return query
    select distinct on (se.plant) se.plant, a.user_id
      from billing.seats se
      join billing.accounts a on a.id = se.account
      join auth.users u on u.id = a.user_id
      join plants.plant_info i on i.id = se.plant
     where se.closed_at is null and a.user_id <> auth.uid() and i.brand <> 'mock'
       and not exists (select 1 from private.test_users t where t.user_id = a.user_id)
       and (select st.state in ('trialing', 'active', 'past_due') and not st.must_choose
              from billing.account_status(a.id, now()) st)
       and exists (select 1 from private.readable_seats(a.user_id) r where r.plant = se.plant and r.account = a.id)
       and se.plant not in (select public.my_plant_ids())
     order by se.plant, se.chosen_at, a.user_id;
end $function$;
