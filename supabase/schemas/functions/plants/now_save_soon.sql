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
