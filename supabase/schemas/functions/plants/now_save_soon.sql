CREATE OR REPLACE FUNCTION plants.now_save_soon(p_plant bigint)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  -- builds the plant's answer now, or, while another build holds it, marks it due (plants.now_due)
  if pg_try_advisory_xact_lock(hashtext('plants.now'), hashtext(p_plant::text)) then
    perform plants.now_save(p_plant);
  else
    perform plants.now_due(p_plant);
  end if;
end $function$;
