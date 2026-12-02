CREATE OR REPLACE FUNCTION plants.unkept(p_plant bigint DEFAULT NULL::bigint)
 RETURNS SETOF bigint
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- SOLAR-749: the plants nobody keeps that still have settings or import records (p_plant: that one only).
  -- Deletes nothing: the list a person can read before plants.purge is turned on (LET_GO_ON). All five:
  --   its readings were deleted (billing.purge_now: no account keeps it, or its time was up)
  --   no owner's login lists it, whatever the login's state, also when it is off the login now
  --   no account has claimed it, and none has it chosen, paid or not
  --   no account lost its claim to it because the share went missing (list_seen, 50 minutes: it may be
  --   the brand's fault), unless that account is deleted, or later gave the plant up or removed a
  --   login that had it. billing.account_events tells them apart: the poller's release is an unclaim by
  --   'share_gone', the owner's own is an unclaim by anyone else, or a remove_login
  --   no payment that names it, or of an account that chose it, is open
  with missing as materialized (
    select distinct x.plant::bigint as plant
      from billing.account_events e join billing.accounts a on a.id = e.account
     cross join jsonb_array_elements_text(e.after->'plants') x(plant)
     where e.kind = 'unclaim' and e.actor = 'share_gone' and (p_plant is null or x.plant::bigint = p_plant)
       and not exists (select 1 from billing.account_events o
                        where o.account = e.account and o.id > e.id and o.kind in ('unclaim', 'remove_login') and o.actor <> 'share_gone'
                          and case o.kind when 'unclaim' then o.after->'plants' else o.before->'plants' end @> to_jsonb(x.plant::bigint))
  ), u as materialized (
    select f.plant from billing.plant_facts f
     where f.history_purged_at is not null and (p_plant is null or f.plant = p_plant)
       and not exists (select 1 from plants.login_plants lp join plants.logins l on l.id = lp.login
                        where lp.plant = f.plant and l.kind = 'login')
       and not exists (select 1 from plants.claims c where c.plant = f.plant)
       and not exists (select 1 from billing.seats s where s.plant = f.plant and s.closed_at is null)
       and f.plant not in (select m.plant from missing m)
       and f.plant in (select x.plant_id from public.plant_config x union all select x.plant_id from public.config_changes x
                       union all select x.plant_id from private.meta x union all select x.plant_id from private.inverters x
                       union all select x.plant from plants.now x union all select x.plant from plants.login_plants x
                       union all select x.plant from history.imports x union all select x.plant from history.totals x)
  )
  select u.plant from u where not billing.payment_hold(u.plant, clock_timestamp())
$function$;
