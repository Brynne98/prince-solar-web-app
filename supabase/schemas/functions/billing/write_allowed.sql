CREATE OR REPLACE FUNCTION billing.write_allowed(p_versions jsonb, p_at timestamp with time zone, p_lane uuid DEFAULT NULL::uuid)
 RETURNS bigint[]
 LANGUAGE plpgsql
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare
  ok bigint[] := '{}';
  p record;
begin
  for p in select bp.id, bp.version from plants.plant_info bp
            where bp.id in (select k::bigint from jsonb_object_keys(coalesce(p_versions, '{}')) k)
            order by bp.id for share
  loop
    if p.version = (p_versions->>(p.id::text))::bigint
       and (billing.plant_state(p.id, p_at)->>'read_now')::boolean
       -- SOLAR-688: read through p_lane, that login must still be one of the plant's routes, as
       -- billing.reading_routes has them: an open seat of a live account that lists the plant on
       -- this login, or claimed it while this is the brand's share login
       and (p_lane is null or exists (
             select 1 from billing.seats s cross join lateral billing.account_status(s.account, p_at) st
              where s.plant = p.id and s.chosen_at <= p_at and (s.closed_at is null or s.closed_at > p_at)
                and st.state in ('trialing', 'active', 'past_due') and not st.must_choose
                and (exists (select 1 from plants.login_info l join plants.list_info lp on lp.login = l.id
                              where l.id = p_lane and l.account = s.account and l.status = 'ok'
                                and lp.plant = p.id and lp.gone_at is null)
                     or (exists (select 1 from plants.claim_info c where c.plant = p.id and c.account = s.account)
                         and exists (select 1 from plants.login_info sa where sa.id = p_lane and sa.kind = 'share'
                                        and sa.status = 'ok' and sa.brand = plants.brand_of(p.id)))))) then
      ok := ok || p.id;
    end if;
  end loop;
  return ok;
end $function$;
