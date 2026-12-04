CREATE OR REPLACE FUNCTION billing.plan_link_out(p_link billing.plan_links, p_url boolean DEFAULT false)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare
  st text := billing.plan_link_status(p_link);
  stage text;
  g billing.grants;
begin
  select * into g from billing.grants where id = p_link.grant_id;
  stage := case when st <> 'used' then null
                when p_link.claimed_by is null then 'deleted'
                when p_link.started_at is null then 'waiting'
                when g.ends_at is null or g.ends_at > now() then 'running'
                else 'ended' end;
  return jsonb_build_object(
    'id', p_link.id, 'name', p_link.name, 'plan', p_link.plan,
    'plan_name', (select pl.name from billing.plans pl where pl.code = p_link.plan),
    'places', p_link.places, 'months', p_link.months, 'days', p_link.days,
    'status', st, 'stage', stage, 'why_waiting', case when stage = 'waiting' then p_link.start_error end,
    'created_at', p_link.created_at, 'created_by', (select u.email from auth.users u where u.id = p_link.created_by),
    'expires_at', p_link.expires_at, 'link_by', p_link.link_by, 'made_from', p_link.made_from,
    'used_at', p_link.claimed_at,
    'used_by', (select u.email from billing.accounts a join auth.users u on u.id = a.user_id where a.id = p_link.claimed_by),
    'starts_at', p_link.started_at, 'ends_at', g.ends_at,
    'cancelled_at', p_link.cancelled_at, 'cancelled_by', (select u.email from auth.users u where u.id = p_link.cancelled_by),
    'cancel_reason', p_link.cancel_reason,
    'can_copy', st = 'open', 'can_cancel', st = 'open' or coalesce(stage = 'waiting', false),
    'can_make_again', st in ('cancelled', 'expired'),
    'url', case when p_url and st = 'open'
                then 'https://app.princesolarhub.co.za/?signup#plan=' || billing.plan_link_token(p_link.id) end);
end $function$;
