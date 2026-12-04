CREATE OR REPLACE FUNCTION billing.plan_link_find(p_token text, p_lock boolean DEFAULT false)
 RETURNS billing.plan_links
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare l billing.plan_links; h bytea := billing.plan_link_hash(p_token);
begin
  if h is null then return null; end if;
  if p_lock then select * into l from billing.plan_links where token_hash = h for update;
  else select * into l from billing.plan_links where token_hash = h; end if;
  if l.id is null or billing.plan_link_hash(billing.plan_link_token(l.id)) <> h then return null; end if;
  return l;
end $function$;
