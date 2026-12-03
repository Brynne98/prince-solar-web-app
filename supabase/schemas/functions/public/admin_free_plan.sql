CREATE OR REPLACE FUNCTION public.admin_free_plan(p_user uuid, p_action text, p_months integer DEFAULT NULL::integer, p_places integer DEFAULT NULL::integer, p_seen timestamp with time zone DEFAULT NULL::timestamp with time zone, p_dry boolean DEFAULT true)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  acc uuid;
  g_ends timestamptz;
  ends timestamptz;
  dry boolean := coalesce(p_dry, true);
begin
  perform private.require_admin();
  acc := (select a.id from billing.accounts a where a.user_id = p_user);
  if acc is null then raise exception 'They open the app once first' using errcode = 'P0002'; end if;
  if p_action is null or p_action not in ('give', 'extend', 'end') then
    raise exception 'give, extend or end' using errcode = '22023';
  end if;
  if p_action <> 'end' and (p_months is null or p_months not in (6, 12)) then
    raise exception '6 or 12 months' using errcode = '22023';
  end if;
  -- the account first, as every billing command, so the end read here is the one extended
  if not dry then perform billing.lock_account(acc); end if;
  if p_action <> 'give' then
    select g.ends_at into g_ends from billing.grants g
     where g.account = acc and g.starts_at <= now() and g.ends_at > now() order by g.ends_at desc limit 1;
  end if;
  ends := case p_action when 'give' then billing.given_end(acc, p_months)
                        when 'extend' then billing.given_end(acc, p_months, g_ends) end;
  -- the date asked about is the date written: a second press, or a change since, is refused
  if not dry and (p_seen is null or p_seen is distinct from case p_action when 'end' then g_ends else ends end) then
    raise exception 'The plan has changed. Open it again' using errcode = '22023';
  end if;
  return billing.given_plan(acc, p_action, ends, coalesce(p_places, 5), 'launch tester', dry, now(), 'admin:' || auth.uid())
         || jsonb_build_object('seen', case p_action when 'end' then g_ends else ends end);
end $function$;
