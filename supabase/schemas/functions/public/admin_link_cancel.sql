CREATE OR REPLACE FUNCTION public.admin_link_cancel(p_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare l billing.plan_links;
begin
  perform private.require_admin();
  select * into l from billing.plan_links where id = p_id for update;
  if not found then raise exception 'no_link' using errcode = '22023'; end if;
  if l.cancelled_at is null then
    if not (billing.plan_link_out(l)->>'can_cancel')::boolean then
      raise exception '%', case when billing.plan_link_status(l) = 'expired' then 'expired' else 'started' end using errcode = '22023';
    end if;
    update billing.plan_links set cancelled_at = now(), cancelled_by = auth.uid(), cancel_reason = 'admin' where id = l.id returning * into l;
    perform private.admin_note('link_cancel', l.id, jsonb_build_object('claimed', l.claimed_at is not null));
  end if;
  return jsonb_build_object('at', now(), 'links', jsonb_build_array(billing.plan_link_out(l)));
end $function$;
