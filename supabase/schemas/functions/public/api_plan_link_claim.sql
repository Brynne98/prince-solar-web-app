CREATE OR REPLACE FUNCTION public.api_plan_link_claim(p_token text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare
  uid uuid := auth.uid();
  acc uuid;
  l billing.plan_links;
  r text;
  said text;
begin
  acc := billing.account_of(uid);          -- 42501 when signed out
  perform pg_advisory_xact_lock_shared(3, 0);
  perform billing.lock_account(acc);
  delete from private.plan_link_misses where user_id = uid and at < now() - interval '1 hour';
  if (select count(*) from private.plan_link_misses where user_id = uid) >= 10 then
    return jsonb_build_object('result', 'too_many_tries');
  end if;
  l := billing.plan_link_find(p_token, true);
  if l.id is null then
    insert into private.plan_link_misses (user_id) values (uid);
    r := 'unknown';
  elsif l.cancelled_at is not null then r := 'cancelled';
  elsif l.claimed_by = acc then r := 'yours';
  elsif l.claimed_at is not null then r := 'used';
  elsif l.expires_at <= clock_timestamp() then r := 'expired';    -- it may have waited for another claim
  elsif billing.ever_paid(acc) then r := 'paid';
  elsif exists (select 1 from billing.grants g where g.account = acc and (g.ends_at is null or g.ends_at > now())) then r := 'has_plan';
  elsif billing.plan_link_waiting(acc) then r := 'has_link';
  else
    -- what the giving itself would refuse, asked before the link is spent
    begin
      perform billing.given_plan(acc, 'give', billing.given_end(acc, l.months), l.places, 'sign-up link', true,
        -- an ended account can't untick first: it is asked to choose after (must_choose)
        p_actor => case when (billing.account_status(acc, now())).state = 'ended' then 'plan_link' else 'support' end);
    exception when sqlstate '22023' then
      said := sqlerrm;
      r := case when said = 'a payment is in progress' then 'payment_open'
                when said like '% plants are chosen' then 'too_many'
                when said = 'a paid plan is running' then 'has_plan'     -- booked, its first charge not paid
                else 'refused' end;
    end;
  end if;
  if r is null then
    update billing.plan_links set claimed_at = now(), claimed_by = acc where id = l.id;
    perform billing.log_event(acc, now(), 'owner', 'plan_link_claim', null,
      jsonb_build_object('link', l.id, 'plan', l.plan, 'places', l.places, 'months', l.months));
    perform billing.plan_link_start(acc);
    r := 'claimed';
  end if;
  -- a sign-up by email carries the token in the user's own data, so it works where the email is opened
  if r not in ('payment_open', 'too_many') then
    update auth.users set raw_user_meta_data = raw_user_meta_data - 'plan_link' where id = uid and raw_user_meta_data ? 'plan_link';
  end if;
  if l.id is null then return jsonb_build_object('result', r); end if;
  select * into l from billing.plan_links where id = l.id;
  return jsonb_build_object('result', r, 'plan', l.plan,
    'plan_name', (select pl.name from billing.plans pl where pl.code = l.plan), 'places', l.places, 'months', l.months)
    || case when r in ('claimed', 'yours') then jsonb_build_object('started', l.started_at is not null,
         'ends_at', (select g.ends_at from billing.grants g where g.id = l.grant_id)) else '{}' end;
end $function$;
