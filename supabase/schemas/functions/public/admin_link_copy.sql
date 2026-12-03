CREATE OR REPLACE FUNCTION public.admin_link_copy(p_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare l billing.plan_links;
begin
  perform private.require_admin();
  select * into l from billing.plan_links where id = p_id;
  if not found then raise exception 'no_link' using errcode = '22023'; end if;
  if billing.plan_link_status(l) <> 'open' or billing.plan_link_hash(billing.plan_link_token(l.id)) <> l.token_hash then raise exception 'not_open' using errcode = '22023'; end if;
  perform private.admin_note('link_copy', l.id);
  return jsonb_build_object('at', now(), 'links', jsonb_build_array(billing.plan_link_out(l, true)));
end $function$;
