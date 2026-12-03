CREATE OR REPLACE FUNCTION public.api_plan_link(p_token text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare l billing.plan_links; acc uuid; st text;
begin
  if current_setting('request.method', true) in ('GET', 'HEAD') then raise exception 'post only' using errcode = 'PT405'; end if;
  l := billing.plan_link_find(p_token);
  if l.id is null then return jsonb_build_object('status', 'unknown'); end if;
  st := billing.plan_link_status(l);
  if auth.uid() is not null then acc := billing.account_of(auth.uid(), false); end if;
  if st = 'expired' and l.claimed_by = acc then perform billing.plan_link_tell(acc); end if;    -- told here: not again in the app
  return jsonb_build_object('status', st, 'plan', l.plan,
    -- signed in: theirs already, or why it can't be used on this account
    'mine', case when acc is null then null when l.claimed_by = acc then 'yours'
                 when st = 'open' then billing.plan_link_refusal(acc, l) end,
    'plan_name', (select pl.name from billing.plans pl where pl.code = l.plan),
    'places', l.places, 'months', l.months, 'expires_at', l.expires_at);
end $function$;
