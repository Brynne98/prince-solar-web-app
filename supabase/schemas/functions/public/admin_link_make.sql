CREATE OR REPLACE FUNCTION public.admin_link_make(p_id uuid, p_name text, p_plan text, p_months integer, p_days integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'billing', 'pg_temp'
AS $function$
begin
  perform private.require_admin();
  return billing.plan_link_make(p_id, p_name, p_plan, p_months, p_days);
end $function$;
