CREATE OR REPLACE FUNCTION plants.now_save_soon(p_plant bigint, p_at timestamp with time zone DEFAULT now(), p_full boolean DEFAULT false)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare lt text := current_setting('lock_timeout');
begin
  if pg_try_advisory_xact_lock(hashtext('plants.now'), hashtext(p_plant::text)) then
    perform plants.now_save(p_plant, p_at, p_full);
    return;
  end if;
  begin
    perform set_config('lock_timeout', '500ms', true);
    update plants.now set due_at = least(due_at, now()) where plant = p_plant;
    perform set_config('lock_timeout', lt, true);
  exception when lock_not_available then
    raise warning 'plants.now_save_soon %: row busy, not marked due', p_plant;
  end;
end $function$;
