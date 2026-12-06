-- SOLAR-831: a yearly plan ended early by hand (end_sub reason 'ended_early', DEPLOY.md "Promises in the
-- terms" 1). The hand refund of the unused full months less one is recorded first, then the plan ends:
-- end_sub refuses an early end with no refund recorded where one is owed (two full months or more
-- left). The refund email for that refund says "Your <plan> yearly plan ended on <date>. We refunded the
-- unused months, less one month." (mail_facts refund.ended_early); the plan-ended email, whose title names
-- the end, says "We refunded the unused months, less one month." (plan_ended_facts early_refund). No
-- refund: neither. A hand refund's email waits 15 minutes (outbox_on_refund), so it is read after the end.
-- New: billing.final_year_refund, billing.ended_early. Going back: end_sub, mail_facts, plan_ended_facts,
-- outbox_on_refund as before 0402; drop the two new functions.

begin;
set local lock_timeout = '5s';

CREATE OR REPLACE FUNCTION billing.final_year_refund(p_sub uuid, p_end timestamp with time zone)
 RETURNS uuid
 LANGUAGE sql
 STABLE
 SET search_path TO 'billing', 'pg_temp'
AS $function$
  -- SOLAR-831: a yearly plan ended early by hand: the newest hand refund (not failed or given up) of the
  -- paid payment for the year running at the plan's end (its invoice's period ends with the plan's), made
  -- on the day of the end p_end or after it (DEPLOY.md: the refund, then the end, on the end day): an
  -- earlier hand refund of the same payment is not this one
  select r.id from billing.subscriptions sb
    join billing.invoices ri on ri.subscription = sb.id and ri.interval = 'year' and ri.period_end = sb.period_end
    join billing.payment_attempts pa on pa.invoice = ri.id and pa.status = 'success'
    join billing.refunds r on r.attempt = pa.id and r.reason = 'manual' and r.status not in ('failed', 'closed')
   where sb.id = p_sub and sb.interval = 'year' and r.created_at >= p_end - interval '24 hours'
   order by r.created_at desc, r.id desc limit 1
$function$;

CREATE OR REPLACE FUNCTION billing.ended_early(p_sub uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO 'billing', 'pg_temp'
AS $function$
  -- SOLAR-831: the plan's newest ending was by hand, ended early (end_sub reason 'ended_early', DEPLOY.md)
  select coalesce((select e.reason = 'ended_early' from billing.subscriptions sb join billing.account_events e
                     on e.account = sb.account and e.kind = 'plan_ended' and e.after->>'sub' = sb.id::text
                    where sb.id = p_sub and sb.status = 'ended'
                    order by e.at desc, e.id desc limit 1), false)
$function$;

CREATE OR REPLACE FUNCTION billing.end_sub(p_sub uuid, p_ended_at timestamp with time zone, p_reason text, p_at timestamp with time zone, p_actor text, p_bump boolean DEFAULT true)
 RETURNS void
 LANGUAGE plpgsql
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare s billing.subscriptions;
begin
  -- a yearly plan ended early by hand (DEPLOY.md, SOLAR-831): the refund of the unused full months less
  -- one is recorded first, so both emails can say so; none owed (under two full months left): none needed
  if p_reason = 'ended_early' then
    -- locked: a payment settling now can't change the plan between this check and the end
    select * into s from billing.subscriptions where id = p_sub and status in ('active', 'past_due') for update;
    if found and s.interval = 'year'
       -- two calendar months in the account's time zone: 31 Dec to 28 Feb is two
       and (select (p_ended_at at time zone x.z) + interval '2 months' <= (s.period_end at time zone x.z)
              from (select coalesce(a.time_zone, m.default_time_zone) z from billing.accounts a
                      join billing.markets m on m.code = a.market where a.id = s.account) x)
       and billing.final_year_refund(p_sub, p_ended_at) is null then
      raise exception 'end_sub: record the refund for the unused months first (record_refund_event), then end the plan';
    end if;
  end if;
  update billing.subscriptions set status = 'ended', ended_at = p_ended_at, past_due_since = null, version = version + 1
   where id = p_sub and status in ('active', 'past_due') returning * into s;
  if not found then return; end if;
  -- money taken back stays owed when the plan ends (B19)
  update billing.invoices set status = 'void' where subscription = p_sub and status = 'open' and kind <> 'owed';
  if p_bump then perform billing.bump(s.account); end if;
  perform billing.log_event(s.account, p_at, p_actor, 'plan_ended', null,
                            jsonb_build_object('sub', p_sub, 'ended_at', p_ended_at), p_reason);
end $function$;

CREATE OR REPLACE FUNCTION billing.plan_ended_facts(o billing.mail)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO 'billing', 'pg_temp'
AS $function$
  select jsonb_build_object(
    'ended_at', coalesce(o.ended_at, s.ended_at),
    'reason', (select e.reason from billing.account_events e
                where e.account = o.account and e.kind = 'plan_ended' and e.after->>'sub' = o.ref
                  and (o.ended_at is null or (e.after->>'ended_at')::timestamptz = o.ended_at)
                order by e.at desc, e.id desc limit 1),
    'paid_unknown', exists (select 1 from billing.payment_attempts pa
                             where (pa.invoice = (select i.id from billing.invoices i where i.subscription = s.id
                                                     and i.kind = 'renewal' order by i.created_at desc limit 1)
                                    or pa.invoice in (select i.id from billing.invoices i where i.subscription = s.id and i.kind = 'owed'))
                               and pa.channel = 'card_page' and pa.created_at < coalesce(o.ended_at, s.ended_at)
                               and (pa.status in ('created', 'pending', 'unknown')
                                    or (pa.status = 'failed' and pa.gateway_response like 'timeout: %'))),
    -- money taken back still owed at the end (SOLAR-720): the email names it, even if paid since
    'owed_minor', (select coalesce(sum(i.amount_minor), 0) from billing.invoices i
                    where i.account = o.account and i.kind = 'owed' and i.status <> 'void'
                      and i.created_at < coalesce(o.ended_at, s.ended_at)
                      and (i.paid_at is null or i.paid_at >= coalesce(o.ended_at, s.ended_at))),
    -- a yearly plan ended early by hand whose final-year refund is recorded (SOLAR-831): the email says so
    'early_refund', case when billing.ended_early(s.id) and billing.final_year_refund(s.id, s.ended_at) is not null
                         then jsonb_build_object('plan_name', (select p.name from billing.plans p where p.code = s.plan), 'interval', s.interval) end)
    from billing.subscriptions s where s.id::text = o.ref
$function$;

CREATE OR REPLACE FUNCTION billing.mail_facts(q email_queue, p_at timestamp with time zone)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare
  o billing.mail := billing.mail_of(q);
  inv billing.invoices;
  att billing.payment_attempts;
  pm billing.payment_methods;
begin
  -- What a billing email says, read when it is sent (was outbox_take, SOLAR-641): the account's
  -- state now, and the frozen bill a receipt reads.
  if o.invoice is not null then
    select * into inv from billing.invoices where id = o.invoice;
    select * into att from billing.payment_attempts where invoice = inv.id and status in ('success', 'failed')
     order by (status = 'success') desc, created_at desc limit 1;
    -- a failed or refused try's email names that try's card; card_update rows queued before
    -- 0248 have no ref: the latest refused saved-card try on the bill
    if o.key in ('payment_failed', 'card_update', 'payment_due') then
      select * into att from billing.payment_attempts where invoice = inv.id and id::text = o.ref;
      if att.id is null and o.key = 'card_update' then
        select * into att from billing.payment_attempts where invoice = inv.id and channel = 'saved_card' and hard_decline
         order by created_at desc limit 1;
      end if;
    end if;
    if att.payment_method is not null then select * into pm from billing.payment_methods where id = att.payment_method; end if;
  end if;
  return jsonb_build_object(
    'billing', true,
    'reminder', (select k.reminder from billing.outbox_kinds k where k.key = o.key),
    'state', billing.screen_state(o.account, p_at),
    'bill', case when inv.id is not null then jsonb_build_object(
              'id', inv.id, 'kind', inv.kind, 'plan', inv.plan, 'plan_name', inv.plan_name,
              'interval', inv.interval, 'amount_minor', inv.amount_minor, 'currency', inv.currency,
              'next_amount_minor', case when inv.next_interval is not null
                then (select np.amount_minor + inv.extra_places * np.extra_place_minor
                        from billing.price_keeping_offer(inv.plan, (select market from billing.accounts where id = inv.account),
                                                         inv.next_interval, inv.offer, inv.paid_at) np)
                else inv.plan_amount_minor + inv.extra_places * inv.extra_place_minor end,
              'starts_now', inv.kind = 'upgrade' and inv.period_key like '%@%',
              'period_start', inv.period_start, 'period_end', inv.period_end, 'paid_at', inv.paid_at,
              'reference', att.reference, 'card_type', pm.card_type, 'last4', pm.last4) end,
    'refund', (select jsonb_build_object('amount_minor', coalesce(r.amount_minor, pa.amount_minor), 'currency',
                       coalesce(r.currency, pa.currency), 'reference', r.reference, 'reason', r.reason,
                       'paid_at', pa.settled_at, 'paid_minor', pa.amount_minor,
                       -- the card the refunded payment came from, not the one saved now
                       'card_type', rpm.card_type, 'last4', rpm.last4,
                       -- a yearly plan ended early by hand (SOLAR-831): its name and end, only for its final-year
                       -- hand refund (billing.final_year_refund)
                       'ended_early', (select jsonb_build_object('plan_name', p.name, 'interval', sb.interval, 'ended_at', sb.ended_at)
                                         from billing.invoices ri join billing.subscriptions sb on sb.id = ri.subscription
                                         join billing.plans p on p.code = sb.plan
                                        where r.reason = 'manual' and ri.id = pa.invoice and sb.status = 'ended'
                                          and billing.ended_early(sb.id) and r.id = billing.final_year_refund(sb.id, sb.ended_at)))
                 from billing.refunds r left join billing.payment_attempts pa on pa.id = r.attempt
                 left join billing.payment_methods rpm on rpm.id = pa.payment_method
                where o.key = 'refund' and r.id = o.ref::uuid),
    -- a plan's end: its date, why, and whether a renewal payment was never answered
    'ended', case when o.key = 'plan_ended' then billing.plan_ended_facts(o) end,
    'event', (select jsonb_build_object('kind', e.kind, 'before', e.before, 'after', e.after)
                from billing.account_events e where o.key in ('change_booked', 'change_undone') and e.id = o.ref::bigint),
    'plant', (select jsonb_build_object('id', p.id, 'name', coalesce((select lp.plant_name from plants.list_info lp
                       join plants.login_info l on l.id = lp.login where l.account = o.account and lp.plant = p.id limit 1),
                       (select pu.plant_name from plants.user_plants pu where pu.plant_id = p.id and pu.user_id = q.user_id limit 1)))
                from plants.plant_info p where o.key = 'history_deleted' and p.id = o.ref::bigint));
end $function$;

CREATE OR REPLACE FUNCTION billing.outbox_on_refund()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'billing', 'pg_temp'
AS $function$
begin
  if new.status = 'processed' and (tg_op = 'INSERT' or old.status is distinct from 'processed')
     and new.reason not in ('card_check', 'reversed', 'unknown_account') then
    -- a hand refund's email waits 15 minutes: a yearly plan ended early is refunded first, then ended, and
    -- the email names the end only once end_sub has run (SOLAR-831)
    perform billing.outbox_put(new.account, 'refund', null, new.id::text, 'refund:' || new.id,
                               new.updated_at + case when new.reason = 'manual' then interval '15 minutes' else interval '0' end,
                               null, new.updated_at);
  end if;
  return null;
end $function$;

revoke all on function billing.final_year_refund(uuid, timestamptz) from public, anon, authenticated;
revoke all on function billing.ended_early(uuid) from public, anon, authenticated;

commit;
