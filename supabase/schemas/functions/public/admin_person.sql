CREATE OR REPLACE FUNCTION public.admin_person(p_user uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  u record;
  acc uuid;
begin
  perform private.require_admin();
  select x.id, x.email, x.created_at into u from auth.users x where x.id = p_user;
  if not found then raise exception 'no such person' using errcode = 'P0002'; end if;
  acc := (select a.id from billing.accounts a where a.user_id = p_user);
  return jsonb_build_object(
    'id', u.id, 'email', u.email, 'joined', u.created_at,
    'test', exists (select 1 from private.test_users t where t.user_id = p_user),
    'plan', case when acc is not null then private.admin_plan(acc) end,
    'plants', (select coalesce(jsonb_agg(jsonb_build_object(
                 'name', up.plant_name, 'plant', p.vendor_id,
                 'inverters', (select count(*) from plants.meta_info m where m.plant_id = p.id),
                 'read', coalesce(billing.reads_plant(acc, p.id, now()), false),
                 'last', (select to_timestamp(m.ts) from public.agg_minute m where m.plant_id = p.id order by m.ts desc limit 1))
                 order by up.linked_at, p.id), '[]')
                 from plants.user_plants up join plants.plant_info p on p.id = up.plant_id
                where up.user_id = p_user and up.share_gone_at is null),
    'logins', (select coalesce(jsonb_agg(jsonb_build_object('username', l.username, 'status', l.status, 'ok', l.last_ok_at)
                 order by l.linked_at, l.id), '[]')
                 from plants.login_info l where l.user_id = p_user and l.kind = 'login'),
    'done', private.admin_done(p_user));
end $function$;
