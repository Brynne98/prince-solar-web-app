CREATE OR REPLACE FUNCTION public.admin_links(p_status text DEFAULT NULL::text, p_limit integer DEFAULT 100, p_before timestamp with time zone DEFAULT NULL::timestamp with time zone)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'billing', 'pg_temp'
AS $function$
begin
  perform private.require_admin();
  if p_status not in ('open', 'used', 'cancelled', 'expired') then raise exception 'bad_status' using errcode = '22023'; end if;
  return jsonb_build_object('at', now(), 'links', coalesce((
    select jsonb_agg(billing.plan_link_out(x) order by x.created_at desc, x.id)
      from (select l.* from billing.plan_links l
             where (p_status is null or billing.plan_link_status(l) = p_status) and (p_before is null or l.created_at < p_before)
             order by l.created_at desc, l.id limit least(greatest(coalesce(p_limit, 100), 1), 200)) x), '[]'::jsonb));
end $function$;
