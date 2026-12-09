CREATE OR REPLACE FUNCTION private.email_sweeps()
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare v_lock text := current_setting('lock_timeout');
begin
  -- SOLAR-869: notify-email's sweeps, run by its cron job itself every minute (they were the edge
  -- function's first step): what they queue is seen by private.email_due in the same run. One
  -- failing does not stop the other or the call; each failure is noted, as the function did.
  -- A restored or cloned database runs none (private.jobs_on, as private.call_fn). A lock wait is
  -- cut at 10 s, and a cancel (statement_timeout) is caught too, so a stuck sweep never holds
  -- back the mail already due. A statement timeout is noted as statement_timeout, for the capacity
  -- watch (SOLAR-870), not as the sweep's failure
  if not private.jobs_on() then return; end if;
  perform set_config('lock_timeout', '10s', true);
  begin
    perform public.billing_jobs('outbox_sweep');
  exception when others or query_canceled then
    begin   -- the note is best effort: its own lock wait must not stop the call
      perform public.error_notes_add(jsonb_build_array(jsonb_build_object('fn', 'notify-email', 'kind', case when sqlstate = '57014' and sqlerrm like '%statement timeout%' then 'statement_timeout' else 'outbox_sweep_failed' end,
                                                                           'sample', sqlerrm)));
    exception when others or query_canceled then raise warning 'notify-email: outbox_sweep_failed not noted: %', sqlerrm;
    end;
  end;
  begin
    perform public.email_sweep();
  exception when others or query_canceled then
    begin   -- the note is best effort: its own lock wait must not stop the call
      perform public.error_notes_add(jsonb_build_array(jsonb_build_object('fn', 'notify-email', 'kind', case when sqlstate = '57014' and sqlerrm like '%statement timeout%' then 'statement_timeout' else 'email_sweep_failed' end,
                                                                           'sample', sqlerrm)));
    exception when others or query_canceled then raise warning 'notify-email: email_sweep_failed not noted: %', sqlerrm;
    end;
  end;
  perform set_config('lock_timeout', v_lock, true);
end $function$;
