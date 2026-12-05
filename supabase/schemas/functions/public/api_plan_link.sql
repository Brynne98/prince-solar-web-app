CREATE OR REPLACE FUNCTION public.api_plan_link(p_token text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare l billing.plan_links; acc uuid; st text; pend boolean;
begin
  if current_setting('request.method', true) in ('GET', 'HEAD') then raise exception 'post only' using errcode = 'PT405'; end if;
  if auth.uid() is not null then acc := billing.account_of(auth.uid(), false); end if;
  -- a payment not answered yet, read before the link: a webhook that settles it in between has also
  -- ended the link as used by then, so the link never reads expired for a payment made in time (Sol)
  pend := acc is not null and billing.try_open(acc);
  l := billing.plan_link_find(p_token);
  if l.id is null then return jsonb_build_object('status', 'unknown'); end if;
  st := billing.plan_link_shown(l);
  return jsonb_build_object('status', st, 'plan', l.plan,
    -- signed in: theirs already, or why it can't be used on this account. Theirs, its time over and a
    -- payment not answered yet: payment_open, nothing said, the payment decides (plan_link_over)
    'mine', case when acc is null then null
                 when l.claimed_by = acc and st = 'expired' and pend then 'payment_open'
                 when l.claimed_by = acc then 'yours'
                 when st = 'open' then billing.plan_link_refusal(acc, l) end,
    'plan_name', (select pl.name from billing.plans pl where pl.code = l.plan),
    'places', l.places, 'months', l.months, 'expires_at', l.expires_at);
end $function$;
