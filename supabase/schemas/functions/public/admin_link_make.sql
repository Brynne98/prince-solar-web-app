CREATE OR REPLACE FUNCTION public.admin_link_make(p_id uuid, p_name text, p_plan text, p_months integer, p_days integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare
  l billing.plan_links;
  who text := btrim(p_name);
  made boolean;
begin
  perform private.require_admin();
  if p_id is null then raise exception 'bad_id' using errcode = '22023'; end if;
  if who is null or char_length(who) not between 1 and 80 then raise exception 'bad_name' using errcode = '22023'; end if;
  if p_plan is null or p_plan not in ('home', 'family') then raise exception 'bad_plan' using errcode = '22023'; end if;
  if p_months is null or p_months not in (6, 12) then raise exception 'bad_months' using errcode = '22023'; end if;
  if p_days is null or p_days not in (7, 30) then raise exception 'bad_days' using errcode = '22023'; end if;
  insert into billing.plan_links (id, token_hash, name, plan, places, months, days, created_at, created_by, expires_at)
  values (p_id, billing.plan_link_hash(billing.plan_link_token(p_id)), who, p_plan,
          (select pl.places from billing.plans pl where pl.code = p_plan), p_months, p_days,
          now(), auth.uid(),
          -- the end of that day, so "by 3 January" is all of 3 January
          (select (date_trunc('day', (now() + make_interval(days => p_days)) at time zone m.default_time_zone) + interval '1 day') at time zone m.default_time_zone
                  - interval '1 second' from billing.markets m order by m.code limit 1))
  on conflict (id) do nothing;
  made := found;
  select * into l from billing.plan_links where id = p_id;
  if not made and (l.created_by, l.name, l.plan, l.months, l.days) is distinct from (auth.uid(), who, p_plan, p_months, p_days) then
    raise exception 'bad_id' using errcode = '22023';
  end if;
  if made then
    perform private.admin_note('link_make', l.id, jsonb_build_object('plan', l.plan, 'places', l.places, 'months', l.months, 'days', l.days));
  end if;
  return jsonb_build_object('at', now(), 'links', jsonb_build_array(billing.plan_link_out(l, true)));
end $function$;
