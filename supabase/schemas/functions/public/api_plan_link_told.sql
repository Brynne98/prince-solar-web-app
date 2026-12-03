CREATE OR REPLACE FUNCTION public.api_plan_link_told()
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'billing', 'pg_temp'
AS $function$
begin
  perform billing.plan_link_told(billing.account_of(auth.uid()));
end $function$;
