CREATE OR REPLACE FUNCTION plants.purge(p_plant bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
 SET lock_timeout TO '200ms'
AS $function$
declare n int; out jsonb := '{}';
begin
  -- off until a person has read plants.unkept() and turned it on (SOLAR-749). The row stays locked:
  -- turning it off waits for a delete under way, and nothing is deleted after
  perform 1 from public.app_config where key = 'LET_GO_ON' and value = 1 for share;
  if not found then return null; end if;
  -- The last step of a plant's delete (private.history_delete_run). Every link, claim and choice
  -- takes this row's lock before it writes, so what is read below holds until this commits.
  -- Never waits for it: a plant being written is left for the next run, and the rows' locks are
  -- waited for 200 ms only, under the 1 s in which a deadlock would fail the owner's own save.
  perform 1 from plants.plants where id = p_plant for update skip locked;
  if not found then
    if exists (select 1 from plants.plants where id = p_plant) then
      raise exception 'plant % is being written', p_plant using errcode = 'lock_not_available';
    end if;
    return null;
  end if;
  if not exists (select 1 from plants.unkept(p_plant)) then return null; end if;
  perform history.forget(p_plant);
  delete from plants.now            where plant = p_plant;    get diagnostics n = row_count; out := out || jsonb_build_object('now', n);
  -- its alert states go with it (their keys cascade)
  delete from public.plant_config   where plant_id = p_plant; get diagnostics n = row_count; out := out || jsonb_build_object('plant_config', n);
  delete from public.config_changes where plant_id = p_plant; get diagnostics n = row_count; out := out || jsonb_build_object('config_changes', n);
  delete from private.meta          where plant_id = p_plant; get diagnostics n = row_count; out := out || jsonb_build_object('meta', n);
  delete from private.inverters     where plant_id = p_plant; get diagnostics n = row_count; out := out || jsonb_build_object('inverters', n);
  -- only the share login's rows are left (plants.unkept): they hold the name
  delete from plants.login_plants   where plant = p_plant;    get diagnostics n = row_count; out := out || jsonb_build_object('login_plants', n);
  -- the plant's id stays, for its free-week record; its zone is its market's again
  update plants.plants set time_zone = (select m.default_time_zone from billing.markets m order by m.code limit 1) where id = p_plant;
  return out;
end $function$;
