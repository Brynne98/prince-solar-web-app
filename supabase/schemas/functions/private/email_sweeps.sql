CREATE OR REPLACE FUNCTION private.email_sweeps()
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  -- SOLAR-869: notify-email's sweeps, run by its cron job itself every minute (they were the edge
  -- function's first step): what they queue is seen by private.email_due in the same run. One
  -- failing does not stop the other or the call; each failure is noted, as the function did
  begin
    perform public.billing_jobs('outbox_sweep');
  exception when others then
    perform public.error_notes_add(jsonb_build_array(jsonb_build_object('fn', 'notify-email', 'kind', 'outbox_sweep_failed',
                                                                         'sample', sqlerrm)));
  end;
  begin
    perform public.email_sweep();
  exception when others then
    perform public.error_notes_add(jsonb_build_array(jsonb_build_object('fn', 'notify-email', 'kind', 'email_sweep_failed',
                                                                         'sample', sqlerrm)));
  end;
end $function$;
