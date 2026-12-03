CREATE OR REPLACE FUNCTION public.api_plan_link(p_token text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare l billing.plan_links;
begin
  select * into l from billing.plan_links where token_hash = billing.plan_link_hash(p_token);
  if not found then return jsonb_build_object('status', 'unknown'); end if;
  return jsonb_build_object('status', billing.plan_link_status(l), 'plan', l.plan,
    'plan_name', (select pl.name from billing.plans pl where pl.code = l.plan),
    'places', l.places, 'months', l.months, 'expires_at', l.expires_at);
end $function$;
