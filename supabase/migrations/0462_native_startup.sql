CREATE FUNCTION public.api_native_startup()
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare
  account jsonb;
  result jsonb;
begin
  if auth.uid() is null then raise exception 'not signed in' using errcode = '42501'; end if;

  -- VOLATILE: resolve a pending plan link before taking one snapshot for all plant reads.
  account := public.api_account_state();
  with inputs as materialized (
    select public.api_me() as profile, public.api_plant_states() as states
  ), marks as (
    -- A conflicting mark anywhere disqualifies the id. Views need both lists.
    select item->'id' as id, coalesce(item->'view', 'false') = 'true' as viewed,
           ord, false as paused
      from inputs, jsonb_array_elements(profile->'plants') with ordinality as p(item, ord)
    union all
    select item->'id', coalesce(item->'view', 'false') = 'true',
           null, item#>>'{state,status}' = 'paused'
      from inputs, jsonb_array_elements(states) as s(item)
  ), candidates as (
    select id, min(ord) as pos, bool_and(viewed) as viewed,
           not bool_or(paused) and (bool_and(viewed) or exists (
             select from jsonb_array_elements(account->'plants') as a(seat)
              where seat->'plant' = id and seat->'read_now' = 'true'
           )) as readable
      from marks
     group by id
    having min(ord) is not null and bool_and(viewed) = bool_or(viewed)
       and (not bool_and(viewed) or bool_or(ord is null))
  ), chosen as (
    -- Reader.sessionChanged without a preferred id. Even paused owners precede views.
    select (id::text)::bigint as plant, readable
      from candidates, inputs
     order by case when viewed then 4
                   when readable and id = profile#>'{prefs,lastPlant}' then 1
                   when readable then 2 else 3 end, pos
     limit 1
  ), answer as materialized (
    select profile, states, plant, case when readable then public.api_overview(plant) end as overview
      from inputs left join chosen on true
  )
  select jsonb_build_object('profile', profile, 'account', account, 'states', states,
           'selected', plant, 'overview', overview, 'today',
           case when overview is not null then public.today_tz(public.plant_tz(plant)) end)
    into result from answer;
  return result;
end $function$;

revoke all on function public.api_native_startup() from public, anon, service_role;
grant execute on function public.api_native_startup() to authenticated;

-- Public capability probe. Publish together with the authenticated RPC.
CREATE FUNCTION public.api_meta()
 RETURNS jsonb
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO ''
AS $function$
  select jsonb_build_object('api', 1, 'min_app', '0.1.0', 'native_startup', 1)
$function$;

revoke all on function public.api_meta() from public;
grant execute on function public.api_meta() to anon, authenticated;
