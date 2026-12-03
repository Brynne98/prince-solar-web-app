CREATE OR REPLACE FUNCTION public.admin_link_again(p_id uuid, p_from uuid, p_name text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare l billing.plan_links;
begin
  perform private.require_admin();
  select * into l from billing.plan_links where id = p_from;
  if not found then raise exception 'no_link' using errcode = '22023'; end if;
  if billing.plan_link_status(l) not in ('cancelled', 'expired') then raise exception 'not_ended' using errcode = '22023'; end if;
  if l.name is null and p_name is null then raise exception 'no_name' using errcode = '22023'; end if;
  return billing.plan_link_make(p_id, coalesce(l.name, p_name), l.plan, l.months, l.days, l.id);
end $function$;
