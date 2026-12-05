-- SOLAR-794 (c): billing rules said once, the plant's own day length.
-- billing.free_ends: the free plan's end notice (a free plan running, no plan booked after it; 2 or
-- 14 days left), read by screen_state, outbox_sweep and outbox_guard (each had its own copy).
-- screen_state free_places: places not yet taken, the free week's or the plan's (was the app's).
-- q_day_agg, api_plant_days: the plant's day from day_start_epoch_tz (was start + 86400; 23 or 25 h
-- at a clock change).
-- Drops public.day_start_epoch (Johannesburg only) and billing.copy_funds_period (old billing
-- copy): nothing calls them.
-- Going back: the functions as 0372 left them; the two dropped ones from 0283 / 0240.

begin;
set local lock_timeout = '5s';

CREATE OR REPLACE FUNCTION billing.free_ends(p_account uuid, p_at timestamp with time zone, p_st billing.status DEFAULT NULL::billing.status, OUT until timestamp with time zone, OUT days integer)
 RETURNS record
 LANGUAGE plpgsql
 STABLE
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare
  st billing.status := coalesce(p_st, billing.account_status(p_account, p_at));
begin
  -- SOLAR-794: the one rule for the free plan's end notice, on the screen (screen_state), its email
  -- (outbox_sweep) and the email's check before it goes (outbox_guard): a free plan running (active,
  -- no paid plan) with no plan booked after it. until: its end; days: 2 in its last 2 days, 14 in
  -- its last 14, else null. Both null when there is none
  if st.state is distinct from 'active' or st.sub is not null or (billing.booked_sub(p_account, p_at)).id is not null then return; end if;
  until := billing.free_until(p_account, p_at);
  days := case when until - p_at <= interval '2 days' then 2 when until - p_at <= interval '14 days' then 14 end;
end $function$;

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
    'free_until', free,
    -- the first charge after a free plan not paid: cancelled at once, unless a charge is open
    'may_cancel_unpaid', first and not billing.try_open(p_account),
    -- the plan never paid (booked, or that one): what a cancel names
    'unpaid_plan', coalesce((billing.booked_sub(p_account, p_at)).id, case when first then sub.id end),
    -- the free plan's last 14 and last 2 days, with no plan booked after it (billing.free_ends, SOLAR-794)
    'free_ends_soon', (billing.free_ends(p_account, p_at)).days,
    -- a cancelled paid plan with a free one that goes on past it: until when (null inside: no end)
    'free_after', case when cancel_end > sub.period_end then
                    jsonb_build_object('until', case when cancel_end <> 'infinity' then cancel_end end) end,
    'retention_days', m.retention_days,
    'trial_places', m.trial_places,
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

CREATE OR REPLACE FUNCTION billing.outbox_sweep(p_at timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare
  a record;
  st billing.status;
  s jsonb;
  n int := 0;
  kept timestamptz;
  d int;
  notice text;
  again bigint;
  free timestamptz;
begin
  if not billing.is_live() then return jsonb_build_object('live', false); end if;
  for a in select id from billing.accounts loop
    st := billing.account_status(a.id, p_at);
    if st.state = 'trialing' and st.trial_ends_at - p_at <= interval '2 days' then
      perform billing.outbox_put(a.id, 'trial_ends_soon', null, extract(epoch from st.trial_ends_at)::bigint::text,
        'trial_ends_soon:' || a.id || ':' || extract(epoch from st.trial_ends_at)::bigint, p_at, st.trial_ends_at, p_at);
    elsif st.state = 'ended' and st.access_ended_at is not null then
      if st.access_ended_at = st.trial_ends_at and p_at < st.trial_ends_at + interval '2 days'
         and not exists (select 1 from billing.subscriptions x where x.account = a.id) then
        perform billing.outbox_put(a.id, 'trial_ended', null, extract(epoch from st.trial_ends_at)::bigint::text,
          'trial_ended:' || a.id || ':' || extract(epoch from st.trial_ends_at)::bigint, p_at, p_at + interval '2 days', p_at);
      end if;
      -- the free plan's end (a grant ended last)
      if p_at < st.access_ended_at + interval '2 days'
         and exists (select 1 from billing.grants g where g.account = a.id and g.ends_at = st.access_ended_at) then
        perform billing.outbox_put(a.id, 'free_ended', null, extract(epoch from st.access_ended_at)::bigint::text,
          'free_ended:' || a.id || ':' || extract(epoch from st.access_ended_at)::bigint, p_at, p_at + interval '2 days', p_at);
      end if;
      foreach d in array array[14, 27] loop
        if p_at >= st.access_ended_at + make_interval(days => d) and p_at < st.access_ended_at + make_interval(days => d + 2) then
          s := billing.account_state(a.id, p_at);
          kept := (select min((p->>'delete_at')::timestamptz) from jsonb_array_elements(s->'plants') p
                    where (p->>'chosen')::boolean and (p->>'delete_at')::timestamptz > p_at);
          if kept is not null then
            perform billing.outbox_put(a.id, 'history_delete_soon', null, extract(epoch from kept)::bigint::text,
              'history_delete_soon:' || d || ':' || a.id || ':' || extract(epoch from st.access_ended_at)::bigint,
              p_at, kept, p_at);
          end if;
        end if;
      end loop;
    elsif st.state = 'past_due' then
      perform billing.payment_reminder_put(a.id, st, p_at);                                    -- 0276
    elsif st.state = 'active' and st.sub is null then
      -- the free plan's last 14 and last 2 days, unless a plan is booked after it (billing.free_ends,
      -- SOLAR-794). One given with less left than that gets only what still fits.
      free := (billing.free_ends(a.id, p_at, st)).until;
      if free is not null then
        foreach d in array array[14, 2] loop
          if p_at >= free - make_interval(days => d) and p_at < free - make_interval(days => d) + interval '2 days'
             and (select min(g.starts_at) from billing.grants g where g.account = a.id and g.ends_at = free) <= free - make_interval(days => d) then
            perform billing.outbox_put(a.id, 'free_ends_soon', null, extract(epoch from free)::bigint::text,
              'free_ends_soon:' || d || ':' || a.id || ':' || extract(epoch from free)::bigint, p_at, free, p_at);
          end if;
        end loop;
      end if;
    elsif st.state = 'active' and st.sub is not null and st.cancel_at is null then
      -- 60 days: terms.html promises it (SOLAR-755)
      if st.interval = 'year' and st.period_end - p_at <= interval '60 days' and st.period_end > p_at then
        notice := 'renewal_soon:' || st.sub || ':' || extract(epoch from st.period_end)::bigint;
        -- dropped unsent while the plan was not renewing (cancelled, unpaid), and it renews again:
        -- a row of its own
        select q.id into again from public.email_queue q join msg.outbox o on o.event_id = q.id and o.channel = 'email'
         where q.user_id = (select x.user_id from billing.accounts x where x.id = a.id)
           and (q.key = notice or starts_with(q.key, notice || ':'))
           and o.status = 'dropped' and o.drop_reason = 'not renewing'
           and o.batch_key is null                  -- never handed to the mail service
         order by q.id desc limit 1;
        perform billing.outbox_put(a.id, 'renewal_soon', null, st.sub::text,
          notice || coalesce(':' || again, ''), p_at, st.period_end, p_at);
      end if;
      if st.period_end - p_at <= interval '30 days' and (billing.money_state(a.id, p_at, st.state)->>'card_expires_first')::boolean then
        perform billing.outbox_put(a.id, 'card_expiring', null, (billing.active_method(a.id)).id::text,
          'card_expiring:' || (billing.active_method(a.id)).id || ':' || extract(epoch from st.period_end)::bigint,
          p_at, st.period_end, p_at);
      end if;
    end if;
  end loop;
  -- billing's emails wait in the one queue (SOLAR-682)
  select count(*) into n from msg.outbox o where o.channel = 'email' and o.status = 'queued'
     and o.kind in (select k.key from billing.outbox_kinds k);
  return jsonb_build_object('queued', n);
end $function$;

CREATE OR REPLACE FUNCTION billing.outbox_guard(o billing.mail, p_at timestamp with time zone)
 RETURNS text
 LANGUAGE plpgsql
 STABLE
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare
  st billing.status;
  inv billing.invoices;
  att billing.payment_attempts;
  ev billing.account_events;
  ms jsonb;
  u uuid;
  pm billing.payment_methods;
begin
  if o.account is null then return 'no account'; end if;
  if o.expires_at is not null and o.expires_at <= p_at then return 'expired'; end if;
  select user_id into u from billing.accounts where id = o.account;
  if u is null then return 'no account'; end if;
  if (select reminder from billing.outbox_kinds where key = o.key) and not public.email_wanted(u, 'reminders') then
    return 'reminders off';
  end if;
  st := billing.account_status(o.account, p_at);
  if o.invoice is not null then select * into inv from billing.invoices where id = o.invoice; end if;
  case o.key
    when 'receipt' then
      if inv.status is distinct from 'paid' then return 'bill not paid'; end if;
    when 'payment_failed' then
      if inv.status is distinct from 'open' then return 'bill settled'; end if;
      if st.state <> 'past_due' then return 'not past due'; end if;
      if st.plan_ends_at <= p_at then return 'past the pay-by date'; end if;
      -- a later try on the same bill has its own email
      if exists (select 1 from billing.payment_attempts pa where pa.invoice = inv.id and pa.status = 'failed'
                    and pa.channel in ('saved_card', 'none')
                    and pa.created_at > (select created_at from billing.payment_attempts where id = o.ref::uuid)) then
        return 'a later try';
      end if;
    when 'card_update', 'payment_due' then
      if inv.status is distinct from 'open' then return 'bill settled'; end if;
      -- money taken back with no plan running: due until paid, card or not
      if inv.kind = 'owed' and st.sub is null then return null; end if;
      if (billing.active_method(o.account)).id is not null then return 'card replaced'; end if;
      if st.state <> 'past_due' then return 'not past due'; end if;
      if st.plan_ends_at <= p_at then return 'past the pay-by date'; end if;
    when 'payment_reminder' then                                                  -- 0276
      return (billing.payment_reminder_check(o.account, o.invoice, p_at)).stop;
    when 'refund' then
      if not exists (select 1 from billing.refunds r where r.id = o.ref::uuid and r.status = 'processed') then
        return 'refund not processed';
      end if;
    when 'plan_ended' then
      if st.state <> 'ended' then return 'plan running again'; end if;
      if (select s.id from billing.subscriptions s where s.account = o.account order by started_at desc limit 1)
         is distinct from o.ref::uuid then return 'a later plan'; end if;
      if o.ended_at is not null
         and (select s.ended_at from billing.subscriptions s where s.id = o.ref::uuid) is distinct from o.ended_at then
        return 'ending no longer current';
      end if;
    when 'change_booked', 'change_undone' then
      select * into ev from billing.account_events where id = o.ref::bigint;
      if exists (select 1 from billing.account_events e where e.account = o.account and e.id > ev.id and e.actor = 'owner'
                    and e.kind in ('cancel', 'undo_cancel', 'downgrade', 'switch_interval')) then
        return 'changed again';
      end if;
      if st.state <> 'active' or st.sub is null then return 'plan not running'; end if;
      ms := billing.money_state(o.account, p_at, st.state);
      if ev.kind = 'cancel' and st.cancel_at is null then return 'cancel undone'; end if;
      if ev.kind = 'undo_cancel' and st.cancel_at is not null then return 'cancelled again'; end if;
      if o.key = 'change_booked' and ev.kind = 'downgrade' and ms->>'next_plan' is distinct from ev.after->>'plan' then
        return 'downgrade changed';
      end if;
      if ev.kind = 'switch_interval' and ms->>'next_interval' is distinct from ev.after->>'interval' then
        return 'interval changed';
      end if;
    when 'card_changed' then
      -- the same card, made active at the time this row was queued for (dedupe_key's last part):
      -- switching back and forth sends one email per real change
      pm := billing.active_method(o.account);
      if pm.id is distinct from o.ref::uuid
         or extract(epoch from coalesce(pm.activated_at, pm.created_at))::bigint::text is distinct from split_part(o.dedupe_key, ':', 3) then
        return 'card replaced';
      end if;
    when 'renewal_soon' then
      if st.state <> 'active' or st.cancel_at is not null or st.sub is distinct from o.ref::uuid then return 'not renewing'; end if;
    when 'card_expiring' then
      if (billing.active_method(o.account)).id is distinct from o.ref::uuid then return 'card replaced'; end if;
      if not (billing.money_state(o.account, p_at, st.state)->>'card_expires_first')::boolean then return 'card fine'; end if;
    when 'trial_ends_soon' then
      if st.state <> 'trialing' or extract(epoch from st.trial_ends_at)::bigint::text <> o.ref then return 'week over or paid'; end if;
    when 'trial_ended' then
      if st.state <> 'ended' or exists (select 1 from billing.subscriptions x where x.account = o.account) then return 'paid'; end if;
    when 'free_ends_soon' then
      -- the screen's and the sweep's rule (billing.free_ends, SOLAR-794)
      if extract(epoch from (billing.free_ends(o.account, p_at, st)).until)::bigint::text is distinct from o.ref then return 'not ending then'; end if;
    when 'free_ended' then
      if st.state <> 'ended' or extract(epoch from st.access_ended_at)::bigint::text is distinct from o.ref then return 'running again'; end if;
    when 'history_delete_soon' then
      if st.state <> 'ended' then return 'plan running again'; end if;
      if not exists (select 1 from jsonb_array_elements(billing.account_state(o.account, p_at)->'plants') p
                      where (p->>'chosen')::boolean and (p->>'delete_at')::timestamptz > p_at) then return 'nothing kept'; end if;
    when 'history_deleted' then
      if st.state <> 'ended' then return 'plan running again'; end if;
      if not exists (select 1 from billing.plant_facts p where p.plant = o.ref::bigint and p.history_purged_at is not null) then
        return 'history back';
      end if;
  end case;
  return null;
end $function$;

CREATE OR REPLACE FUNCTION public.q_day_agg(p_plant bigint, p_day date, p_source text DEFAULT NULL::text, p_peaks boolean DEFAULT false)
 RETURNS TABLE(hm text, pv_w numeric, load_w numeric, batt_w numeric, grid_w numeric, soc numeric, feed_n bigint, row_n bigint, pv_max real, pv_max_ts bigint, load_max real, load_max_ts bigint, grid_max real, grid_max_ts bigint)
 LANGUAGE sql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
  -- a day's 5-minute slots: the minutes' averages, a 5-minute row where its minutes are gone.
  -- p_peaks: *_max, *_max_ts, the slot's top minute and when (the earliest of equals); a 5-minute
  -- row's own top at its start. The day's peaks come from these (api_day, SOLAR-717); the flows
  -- don't ask, and don't pay for them.
  with pz as (select public.plant_tz(p_plant) as tz),
  -- the plant's day, 23 or 25 h at a clock change (SOLAR-794)
  b as (select public.day_start_epoch_tz(p_day, (select tz from pz)) as lo, public.day_start_epoch_tz(p_day + 1, (select tz from pz)) as hi),
  m as (
    select (a.ts - b.lo) / 300 as k,
           min(a.ts) as t,
           round(avg(a.pv_w)::numeric)   as pv_w,
           round(avg(a.load_w)::numeric) as load_w,
           round(avg(a.batt_w)::numeric) as batt_w,
           round(avg(a.grid_w)::numeric) as grid_w,
           round(avg(a.soc)::numeric)    as soc,
           sum(case when coalesce(a.source, 'poller') <> 'poller' then 1 else 0 end) as feed_n,
           count(*) as row_n,
           max(a.pv_w) filter (where p_peaks)::real as pv_max,
           (array_agg(a.ts order by a.pv_w desc nulls last, a.ts) filter (where p_peaks))[1] as pv_max_ts,
           max(a.load_w) filter (where p_peaks)::real as load_max,
           (array_agg(a.ts order by a.load_w desc nulls last, a.ts) filter (where p_peaks))[1] as load_max_ts,
           max(a.grid_w) filter (where p_peaks)::real as grid_max,
           (array_agg(a.ts order by a.grid_w desc nulls last, a.ts) filter (where p_peaks))[1] as grid_max_ts
      from public.agg_minute a, b
     where a.plant_id = p_plant
       and a.ts >= b.lo and a.ts < b.hi
       and (p_source is null or a.source = p_source)
     group by (a.ts - b.lo) / 300
  ),
  f as (
    select (f.ts - b.lo) / 300 as k, f.ts as t,
           round(f.pv_w_avg::numeric), round(f.load_w_avg::numeric), round(f.batt_w_avg::numeric),
           round(f.grid_w_avg::numeric), round(f.soc_avg::numeric),
           (f.n - f.n_poller)::bigint, f.n::bigint,
           case when p_peaks then f.pv_w_max end, f.ts, case when p_peaks then f.load_w_max end, f.ts,
           case when p_peaks then f.grid_w_max end, f.ts
      from public.agg_5m f, b
     where f.plant_id = p_plant
       and f.ts >= b.lo and f.ts < b.hi
       and p_source is null          -- a 5-minute row mixes sources; every caller passes null
       and not exists (select 1 from m where m.k = (f.ts - b.lo) / 300)
  )
  select to_char(public.local_ts_tz(x.t, (select tz from pz)), 'HH24:MI'),
         x.pv_w, x.load_w, x.batt_w, x.grid_w, x.soc, x.feed_n, x.row_n,
         x.pv_max, case when x.pv_max is not null then x.pv_max_ts end,
         x.load_max, case when x.load_max is not null then x.load_max_ts end,
         x.grid_max, case when x.grid_max is not null then x.grid_max_ts end
    from (select * from m union all select * from f) x
   order by x.t
$function$;

CREATE OR REPLACE FUNCTION public.api_plant_days(p_plant bigint DEFAULT NULL::bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  -- plant and day bounds as variables: planned with fixed values, the
  -- (plant_id, ts) keys are used rather than a walk of the ts index
  v_plant bigint := public.my_plant(p_plant);
  v_tz    text   := public.plant_tz(v_plant);
  v_today date   := public.today_tz(v_tz);
  v_lo    bigint := public.day_start_epoch_tz(v_today - 60, v_tz);
  v_days  bigint;
begin
  if exists (select 1 from public.agg_minute where plant_id = v_plant and ts < v_lo)
     or exists (select 1 from public.agg_5m where plant_id = v_plant and ts < v_lo) then
    return jsonb_build_object('days', 61);
  end if;
  select count(*) into v_days
    from generate_series(0, 60) g(i)
   where exists (select 1 from public.agg_minute a
                  where a.plant_id = v_plant
                    and a.ts >= public.day_start_epoch_tz(v_today - g.i, v_tz)
                    and a.ts <  public.day_start_epoch_tz(v_today - g.i + 1, v_tz))
      or exists (select 1 from public.agg_5m f
                  where f.plant_id = v_plant
                    and f.ts >= public.day_start_epoch_tz(v_today - g.i, v_tz)
                    and f.ts <  public.day_start_epoch_tz(v_today - g.i + 1, v_tz));
  return jsonb_build_object('days', v_days);
end $function$;

revoke all on function billing.free_ends(uuid, timestamptz, billing.status) from public, anon, authenticated;

drop function public.day_start_epoch(date);
drop function billing.copy_funds_period(text, date, date, date, timestamptz, billing.subscriptions);

commit;
