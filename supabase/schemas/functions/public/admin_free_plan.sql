CREATE OR REPLACE FUNCTION public.admin_free_plan(p_user uuid, p_action text, p_months integer DEFAULT NULL::integer, p_places integer DEFAULT NULL::integer, p_seen text DEFAULT NULL::text, p_dry boolean DEFAULT true)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  acc uuid;
  ver bigint;
  g billing.grants;
  ends timestamptz;
  seen text;
  dry boolean := coalesce(p_dry, true);
begin
  perform private.require_admin();
  acc := (select a.id from billing.accounts a where a.user_id = p_user);
  if acc is null then raise exception 'They open the app once first' using errcode = 'P0002'; end if;
  if p_action is null or p_action not in ('give', 'extend', 'end') then
    raise exception 'give, extend or end' using errcode = '22023';
  end if;
  if p_action <> 'end' and (p_months is null or p_months not in (3, 6, 12)) then
    raise exception '3, 6 or 12 months' using errcode = '22023';
  end if;
  -- the account first, as every billing command, so what is read here is what is changed
  if not dry then perform billing.lock_account(acc); end if;
  ver := (select a.version from billing.accounts a where a.id = acc);
  if p_action <> 'give' then
    select * into g from billing.grants x
     where x.account = acc and x.starts_at <= now() and (x.ends_at is null or x.ends_at > now())
     order by x.ends_at desc nulls first limit 1;
  end if;
  ends := case p_action when 'give' then billing.given_end(acc, p_months)
                        when 'extend' then billing.given_end(acc, p_months, g.ends_at) end;
  -- what was asked about is what is written: a second press, other choices or any change since is refused
  -- the linked plants too: a link or claim no longer moves the version (SOLAR-776)
  seen := concat_ws('|', acc, ver, p_action, coalesce(p_months, 0), coalesce(p_places, 0), g.id, g.ends_at, ends,
                    (select string_agg(x::text, ',' order by x) from billing.linked_plants(acc) x));
  if not dry and p_seen is distinct from seen then
    raise exception 'The plan has changed. Open it again' using errcode = '22023';
  end if;
  return billing.given_plan(acc, p_action, ends, coalesce(p_places, 5), 'launch tester', dry, now(), 'admin:' || auth.uid())
         || jsonb_build_object('seen', seen);
end $function$;
