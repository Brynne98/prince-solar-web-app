CREATE OR REPLACE FUNCTION public.api_plan_link(p_token text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare l billing.plan_links;
begin
  l := billing.plan_link_find(p_token);
  if l.id is null then return jsonb_build_object('status', 'unknown'); end if;
  return jsonb_build_object('status', billing.plan_link_status(l), 'plan', l.plan,
    'plan_name', (select pl.name from billing.plans pl where pl.code = l.plan),
    'places', l.places, 'months', l.months, 'expires_at', l.expires_at);
end $function$;
