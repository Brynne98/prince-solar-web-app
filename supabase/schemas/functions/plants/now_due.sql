CREATE OR REPLACE FUNCTION plants.now_due(p_plant bigint)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare lt text := current_setting('lock_timeout');
begin
  -- the plant due now: plants.now_due_run builds it within the minute. Never waits for the build lock;
  -- waits for the row only while a build writes it (its last statement, then it commits), so that
  -- build's own due time cannot drop the mark; at most 500 ms, under the 1 s deadlock check, so this
  -- side gives up first in any cycle (the mark lost, nothing failed). A plant with no row yet is
  -- built by the job anyway (SOLAR-934, SOLAR-935)
  begin
    perform set_config('lock_timeout', '500ms', true);
    update plants.now set due_at = least(due_at, now()) where plant = p_plant;
    perform set_config('lock_timeout', lt, true);
  exception when lock_not_available then
    raise warning 'plants.now_due %: row busy, not marked due', p_plant;
  end;
end $function$;
