CREATE OR REPLACE FUNCTION public.api_plan_link_claim(p_token text, p_user uuid)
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
begin
  if uid is not null and p_user is distinct from uid then return jsonb_build_object('result', 'other_account'); end if;
  acc := billing.account_of(uid);          -- 42501 when signed out
  perform pg_advisory_xact_lock_shared(3, 0);
  perform billing.lock_account(acc);
  delete from private.plan_link_misses where user_id = uid and at < now() - interval '1 hour';
  if (select count(*) from private.plan_link_misses where user_id = uid) >= 10 then
    return jsonb_build_object('result', 'too_many_tries');
  end if;
  l := billing.plan_link_find(case when p_token like '%.%' then billing.plan_link_unseal(p_token, uid) else p_token end, true);
  if l.id is null then
    insert into private.plan_link_misses (user_id) values (uid);
    r := 'unknown';
  elsif billing.plan_link_shown(l) = 'cancelled' then r := 'cancelled';
  elsif billing.plan_link_status(l) = 'expired' and l.claimed_by = acc and billing.try_open(acc) then r := 'payment_open';
  elsif billing.plan_link_status(l) = 'expired' then r := 'expired';    -- it may have waited for another claim
  elsif l.claimed_by = acc then r := 'yours';
  elsif l.claimed_at is not null then r := 'used';
  else r := billing.plan_link_refusal(acc, l);     -- null: none
  end if;
  if r is null then
    -- only now: held with another's link, two claims could wait on each other
    perform billing.plan_link_lapse(acc);
    update billing.plan_links set claimed_at = now(), claimed_by = acc,
           -- the end of that day on the owner's clock, so "by 3 January" is all of 3 January
           link_by = (select (date_trunc('day', (now() + interval '30 days') at time zone z) + interval '1 day') at time zone z - interval '1 second'
                        from (select coalesce(a.time_zone, m.default_time_zone) as z from billing.accounts a
                                join billing.markets m on m.code = a.market where a.id = acc) t)
     where id = l.id;
    perform billing.log_event(acc, now(), 'owner', 'plan_link_claim', null,
      jsonb_build_object('link', l.id, 'plan', l.plan, 'places', l.places, 'months', l.months));
    perform billing.plan_link_start(acc);
    r := 'claimed';
  end if;
  -- what the sign-up carried is done with once its own link is answered for good; another link's stays
  if r <> 'payment_open' then
    update auth.users set raw_user_meta_data = raw_user_meta_data - 'plan_link'
     where id = uid and (raw_user_meta_data->>'plan_link' = p_token or left(raw_user_meta_data->>'plan_link', 36) = l.id::text);
  end if;
  if l.id is null then return jsonb_build_object('result', r); end if;
  select * into l from billing.plan_links where id = l.id;
  return jsonb_build_object('result', r, 'plan', l.plan,
    'plan_name', (select pl.name from billing.plans pl where pl.code = l.plan), 'places', l.places, 'months', l.months)
    || case when r in ('claimed', 'yours') then jsonb_build_object('started', l.started_at is not null, 'by', l.link_by,
         'time_zone', (select coalesce(a.time_zone, m.default_time_zone) from billing.accounts a join billing.markets m on m.code = a.market where a.id = acc),
         'ends_at', (select g.ends_at from billing.grants g where g.id = l.grant_id)) else '{}' end
    -- mine: the account's own claim, its payment going through: no card for it (SOLAR-777)
    || case when r = 'payment_open' then jsonb_build_object('mine', l.claimed_by is not distinct from acc) else '{}' end;
end $function$;
