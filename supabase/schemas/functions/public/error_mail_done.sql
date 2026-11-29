CREATE OR REPLACE FUNCTION public.error_mail_done(p_key text)
 RETURNS void
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
  update private.error_mail_state set pending = null, pending_key = null where id and pending_key = p_key
$function$;
