-- SOLAR-949: Billing says where the places come from and what goes on after a cancel. screen_state
-- sends given_places (grants now) and free_after.places (grants at the paid plan's end), so the app
-- no longer works them out from places less the plan's.

CREATE OR REPLACE FUNCTION billing.screen_state(p_account uuid, p_at timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare
  s jsonb;
  a billing.accounts;
  m billing.markets;
  sub billing.subscriptions;
  last_sub billing.subscriptions;
  next_places int;
  first boolean := false;
  free timestamptz;           -- the free plan's end
  cancel_end timestamptz;     -- when a cancel would stop readings: a given plan may go on past the paid one
  prices jsonb;
  plant_list jsonb;
  v_ended timestamptz;
  ended_why text;             -- why access ended (SOLAR-850)
begin
  s := billing.account_state(p_account, p_at);
  if s is null then return null; end if;
  select * into a from billing.accounts where id = p_account;
  select * into m from billing.markets where code = a.market;
  if s->>'state' in ('active', 'past_due') then
    sub := billing.live_sub(p_account);
    if sub.started_at > p_at then sub := null; end if;      -- booked, not running
  end if;
  free := case when s->>'state' = 'active' and s->>'plan' is null then billing.free_until(p_account, p_at) end;
  select * into last_sub from billing.subscriptions where account = p_account and started_at <= p_at
   order by started_at desc limit 1;
  if sub.id is not null then
    next_places := coalesce((select pl.places from billing.prices pr join billing.plans pl on pl.code = pr.plan
                              where pr.id = sub.next_price),
                            (select places from billing.plans where code = sub.plan))
                   + coalesce(sub.next_extra_places, sub.extra_places) + billing.grant_places(p_account, p_at);
    select greatest(sub.period_end, coalesce(max(coalesce(g.ends_at, 'infinity')), '-infinity')) into cancel_end
      from billing.grants g where g.account = p_account and g.starts_at <= sub.period_end;
    -- its first charge never paid: a cancel ends it at once
    first := coalesce(billing.first_charge_unpaid(p_account, p_at) = sub.id, false);
    if first then cancel_end := p_at; end if;
  end if;

  -- SOLAR-850: why access ended, the cause of its end (access_ended_at): a plan from us (grant), the
  -- free week, else the last plan's end: the job's reason once it has ended it (plan_ended), before
  -- that a booked cancel or the unpaid cutoff. Unpaid on money a lost dispute took back: dispute.
  if s->>'state' = 'ended' and s->>'access_ended_at' is not null then
    v_ended := (s->>'access_ended_at')::timestamptz;
    ended_why := case
      when exists (select 1 from billing.grants g where g.account = p_account and g.ends_at = v_ended) then 'grant'
      when last_sub.status = 'ended' and last_sub.ended_at = v_ended then (select e.reason from billing.account_events e
                                            where e.account = p_account and e.kind = 'plan_ended' and e.after->>'sub' = last_sub.id::text
                                            order by e.at desc, e.id desc limit 1)
      when a.trial_ends_at = v_ended then 'free_week'
      -- not ended by the job yet: a booked cancel ends on the period's end, else it is the unpaid cutoff
      when last_sub.status <> 'ended' and last_sub.cancel_at_period_end and last_sub.period_end = v_ended then 'cancelled'
      when last_sub.status <> 'ended' then 'unpaid' end;
    if ended_why = 'unpaid' and exists (
         select 1 from billing.invoices i
           join billing.account_events e on e.account = i.account and e.kind = 'money_owed'
                                        and e.after->>'bill' = i.id::text and e.reason = 'dispute_lost'
          -- the plan's own bill, or one owed on the account before it (a dispute lost while no plan ran)
          where i.account = p_account and (i.subscription = last_sub.id or i.subscription is null) and i.kind = 'owed' and i.created_at < v_ended
            and (i.paid_at is null or i.paid_at >= v_ended)) then
      ended_why := 'dispute';
    end if;
  end if;

  select coalesce(jsonb_agg(jsonb_build_object(
           'plan', pl.code, 'name', pl.name, 'places', pl.places, 'interval', iv.x,
           'amount_minor', pr.amount_minor, 'list_minor', lp.amount_minor, 'offer', pr.offer,
           'currency', m.currency) order by pl.places, iv.x), '[]'::jsonb)
    into prices
    from billing.plans pl cross join (values ('month'), ('year')) iv (x)
    cross join lateral billing.price_shown(p_account, pl.code, iv.x, p_at) pr
    cross join lateral billing.price_for(pl.code, a.market, iv.x, null, p_at) lp
   where pr.id is not null;

  -- each plant: what letting it go would do, and a booked drop
  select coalesce(jsonb_agg(p || jsonb_build_object(
           -- before and in the free week, a plant that had its free week on another account needs a
           -- plan; may_start: not read now, not being deleted, nor that (SOLAR-820, was the app's)
           'week_used_elsewhere', s->>'state' in ('none', 'trialing') and coalesce((p->>'trial_used_elsewhere')::boolean, false),
           'may_start', not coalesce((p->>'chosen')::boolean, false) and not coalesce((p->>'deleting')::boolean, false)
                        and not (s->>'state' in ('none', 'trialing') and coalesce((p->>'trial_used_elsewhere')::boolean, false)),
           'kept_elsewhere', billing.kept_elsewhere(p_account, (p->>'plant')::bigint, p_at),
           -- a payment on its way: letting it go now keeps its history until that payment is answered
           'payment_hold', billing.payment_hold((p->>'plant')::bigint, p_at),
           'drop_at_period_end', coalesce((select se.drop_at_period_end from billing.seats se
                                             where se.account = p_account and se.plant = (p->>'plant')::bigint
                                               and se.closed_at is null), false),
           -- the logins that list it now, and the ones it went from (removing the last route deletes it)
           'logins', coalesce((select jsonb_agg(l.id order by l.linked_at, l.id) from plants.login_info l
                                 join plants.list_info lp on lp.login = l.id
                                where l.account = p_account and lp.plant = (p->>'plant')::bigint and lp.gone_at is null), '[]'::jsonb),
           'gone_logins', coalesce((select jsonb_agg(l.id order by l.linked_at, l.id) from plants.login_info l
                                      join plants.list_info lp on lp.login = l.id
                                     where l.account = p_account and lp.plant = (p->>'plant')::bigint and lp.gone_at is not null), '[]'::jsonb),
           'claimed', exists (select 1 from plants.claim_info c where c.account = p_account and c.plant = (p->>'plant')::bigint),
           -- it came through the share: removing the shared group lets it go (api_link_remove)
           'shared', exists (select 1 from plants.user_plants pu join plants.login_info sa on sa.id = pu.account_id
                              where sa.kind = 'share' and pu.plant_id = (p->>'plant')::bigint
                                and pu.user_id = a.user_id))
         order by (p->>'plant')::bigint), '[]'::jsonb)
    into plant_list from jsonb_array_elements(s->'plants') p;

  return s || jsonb_build_object(
    'plants', plant_list,
    'at', p_at,                                  -- when this was read: dates before it have passed
    'time_zone', coalesce(a.time_zone, m.default_time_zone),
    'locale', a.locale,
    'plan_name', (select name from billing.plans where code = s->>'plan'),
    'next_plan_name', (select name from billing.plans where code = s->>'next_plan'),
    'next_places', next_places,
    'fit_all_name', (select name from billing.plans where code = s->>'fit_all_plan'),
    'last_plan', last_sub.plan,
    'last_plan_name', (select name from billing.plans where code = last_sub.plan),
    'had_plan', last_sub.id is not null,
    -- ended on a plan from us (a grant ended last), not on a paid plan or the free week
    'grant_ended', s->>'state' = 'ended' and exists (select 1 from billing.grants g where g.account = p_account
                      and g.ends_at = (s->>'access_ended_at')::timestamptz),
    -- why access ended: free_week, cancelled, unpaid, dispute, grant (or the job's own reason, e.g.
    -- ended_early); null while not ended (SOLAR-850)
    'ended_reason', ended_why,
    'free_until', free,
    -- the first charge after a free plan not paid: cancelled at once, unless a charge is open
    'may_cancel_unpaid', first and not billing.try_open(p_account),
    -- the plan never paid (booked, or that one): what a cancel names
    'unpaid_plan', coalesce((billing.booked_sub(p_account, p_at)).id, case when first then sub.id end),
    -- the free plan's last 14 and last 2 days, with no plan booked after it (billing.free_ends, SOLAR-794)
    'free_ends_soon', (billing.free_ends(p_account, p_at)).days,
    -- a cancelled paid plan with a free one that goes on past it: until when (null inside: no end)
    -- places: the given places still running then, what Billing says goes on, and until the first of
    -- them ends, so the count holds to that date (SOLAR-949)
    -- only while the paid end is ahead and some given place runs past it (a first charge unpaid moves
    -- cancel_end to now: no grant, no free_after) (SOLAR-949)
    'free_after', case when cancel_end > sub.period_end and sub.period_end > p_at
                        and billing.grant_places(p_account, sub.period_end) > 0 then
                    jsonb_build_object('until', (select nullif(min(coalesce(g.ends_at, 'infinity')), 'infinity') from billing.grants g
                                                   where g.account = p_account and g.starts_at <= sub.period_end
                                                     and (g.ends_at is null or g.ends_at > sub.period_end)),
                                       'places', billing.grant_places(p_account, sub.period_end)) end,
    -- the places given free now (grants), counted apart from the paid plan's on Billing (SOLAR-949)
    'given_places', billing.grant_places(p_account, p_at),
    -- the paid plan's share of the places: the rest of them, so the two always add up to places,
    -- null with no paid plan running (its end passed before the job ran: none) (SOLAR-949)
    'plan_places', case when sub.id is not null then nullif(greatest((s->>'places')::int - billing.grant_places(p_account, p_at), 0), 0) end,
    'retention_days', m.retention_days,
    'trial_places', m.trial_places,
    -- the places a pick of the plants read now fills: the free week's (before it and in it), else
    -- the plan's (SOLAR-820, was the app's)
    'choose_places', case when s->>'state' in ('none', 'trialing') then m.trial_places else (s->>'places')::int end,
    -- SOLAR-794: places not yet taken: the free week's (before it and in it), else the plan's (was the app's)
    'free_places', case when s->>'state' in ('none', 'trialing') then greatest(m.trial_places - (s->>'chosen')::int, 0)
                        else (s->>'open')::int end,
    -- the free week's last two days; a booked cancel's last three
    'trial_ends_soon', s->>'state' = 'trialing' and (s->>'trial_ends_at')::timestamptz - p_at <= interval '2 days',
    'cancel_soon', (s->>'cancel_at')::timestamptz - p_at <= interval '3 days',
    -- what a cancel (booked now, or already booked) means: this account's deadline, shown when
    -- it is the one that decides for a chosen plant, that is no other account would keep that
    -- plant's history longer on what is booked now. Null: no such plant.
    'if_cancelled_delete_at', case when sub.id is not null and cancel_end <> 'infinity'
                                    and exists (select 1 from jsonb_array_elements(plant_list) p
                                                 where (p->>'chosen')::boolean and not (p->>'purged')::boolean
                                                   and coalesce(billing.kept_by_others_until(p_account, (p->>'plant')::bigint, p_at),
                                                                '-infinity') <= cancel_end + make_interval(days => m.retention_days))
                                   then cancel_end + make_interval(days => m.retention_days) end,
    -- the earliest "kept until" among the chosen plant_list (null: nothing waits to be deleted)
    'history_kept_until', (select min((p->>'delete_at')::timestamptz) from jsonb_array_elements(plant_list) p
                            where (p->>'chosen')::boolean and (p->>'delete_at')::timestamptz > p_at),
    'history_purged', exists (select 1 from jsonb_array_elements(plant_list) p where (p->>'chosen')::boolean and (p->>'purged')::boolean),
    'prices', prices,
    'logins', coalesce((select jsonb_agg(jsonb_build_object('id', l.id, 'brand', l.brand, 'username', l.username,
                          'status', l.status) order by l.linked_at)
                          from plants.login_info l where l.account = p_account), '[]'::jsonb),
    'bills', coalesce((select jsonb_agg(b order by b->>'paid_at' desc) from (
                select jsonb_build_object('id', i.id, 'kind', i.kind, 'plan', i.plan,
                         'plan_name', i.plan_name, 'interval', i.interval,
                         'starts_now', i.kind = 'upgrade' and i.period_key like '%@%',
                         'amount_minor', i.amount_minor, 'currency', i.currency, 'paid_at', i.paid_at,
                         'period_start', i.period_start, 'period_end', i.period_end,
                         'taken_at', case when i.kind = 'owed' then i.created_at end,
                         -- what came back of it (all, or part): the payment stays listed (SOLAR-489)
                         'refunded_minor', (select coalesce(sum(coalesce(r.amount_minor, pa.amount_minor)), 0)
                                              from billing.payment_attempts pa join billing.refunds r on r.attempt = pa.id
                                             where pa.invoice = i.id and r.status = 'processed'
                                               and pa.status in ('success', 'reversed'))) b
                  from billing.invoices i
                 where i.account = p_account and i.status = 'paid' and i.kind <> 'card_check' and i.amount_minor > 0
                 order by i.paid_at desc limit 6) x), '[]'::jsonb));
end $function$;
