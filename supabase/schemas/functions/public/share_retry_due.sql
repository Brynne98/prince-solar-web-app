CREATE OR REPLACE FUNCTION public.share_retry_due()
 RETURNS uuid
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select plants.share_retry_at(now())
$function$;
