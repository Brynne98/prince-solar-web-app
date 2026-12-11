-- SOLAR-934: 10 Dec 16:11 UTC an owner's re-link failed with "deadlock detected". link_login_live held
-- the plant's row (private.login_lock -> billing.lock_plants); its status update fired now_on_login,
-- which waited for the plant's build lock ('plants.now', plants.now_save). plants.now_due_run held that
-- lock and waited for the plant's row. The two triggers that build inside their caller's transaction
-- (now_on_login, now_on_config) now never wait for that lock: a plant another build holds is marked
-- due now, and the job's next minute builds it (as poll_commit_v2 since 0408, SOLAR-771).
-- Going back: the two triggers as 0433 left them, the helper dropped.

begin;
set local lock_timeout = '5s';

-- builds the plant's answer now, or, while another build holds it, marks it due now. Never waits:
-- the mark skips a row that build is writing (it commits at once, and its own due time is kept)
CREATE OR REPLACE FUNCTION plants.now_save_soon(p_plant bigint)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  if pg_try_advisory_xact_lock(hashtext('plants.now'), hashtext(p_plant::text)) then
    perform plants.now_save(p_plant);
  else
    update plants.now set due_at = least(due_at, now())
     where plant = (select x.plant from plants.now x where x.plant = p_plant for update skip locked);
  end if;
end $function$;
revoke all on function plants.now_save_soon(bigint) from public, anon, authenticated;

CREATE OR REPLACE FUNCTION plants.now_on_login()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  perform plants.now_save_soon(lp.plant) from plants.login_plants lp where lp.login = new.id order by lp.plant;
  return null;
end $function$;

CREATE OR REPLACE FUNCTION plants.now_on_config()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  if (new.has_grid, new.features_source, new.has_battery, new.tariff_import, new.battery_kwh, new.battery_reserve_pct, new.grid_ask_at, new.tariff_export, new.system_kwp, new.show_export)
     is distinct from (old.has_grid, old.features_source, old.has_battery, old.tariff_import, old.battery_kwh, old.battery_reserve_pct, old.grid_ask_at, old.tariff_export, old.system_kwp, old.show_export) then
    perform plants.now_save_soon(new.plant_id);
  end if;
  return null;
end $function$;

commit;
