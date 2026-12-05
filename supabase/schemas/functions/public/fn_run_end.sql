CREATE OR REPLACE FUNCTION public.fn_run_end(p_id uuid, p_status integer)
 RETURNS void
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
  update private.fn_runs set ended_at = now(), status = p_status where id = p_id and ended_at is null
$function$;
