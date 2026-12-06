-- SOLAR-831: a yearly plan ended early by hand (end_sub reason 'ended_early', DEPLOY.md) and its hand
-- refund: the refund email's facts carry the plan's name, interval and end, so the email names the end
-- instead of "Your plan stays as it is": only a yearly plan, a hand refund made after the end, of the
-- paid payment for the year running then. billing.mail_facts adds refund.ended_early; nothing else.
-- Going back: mail_facts as 0301.

begin;
set local lock_timeout = '5s';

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
                       -- a yearly plan ended early by hand (SOLAR-831): its name and end, only for a hand refund
                       -- made after that end, of the paid payment for the year that was running then
                       'ended_early', (select jsonb_build_object('plan_name', p.name, 'interval', sb.interval, 'ended_at', sb.ended_at)
                                         from billing.invoices ri join billing.subscriptions sb on sb.id = ri.subscription
                                         join billing.plans p on p.code = sb.plan
                                         cross join lateral (select e.reason, e.at from billing.account_events e
                                                where e.account = sb.account and e.kind = 'plan_ended' and e.after->>'sub' = sb.id::text
                                                order by e.at desc, e.id desc limit 1) ev
                                        where r.reason = 'manual' and pa.status = 'success' and ri.id = pa.invoice
                                          and sb.status = 'ended' and sb.interval = 'year' and ri.interval = 'year'
                                          and ri.period_end = sb.period_end
                                          and ev.reason = 'ended_early' and r.created_at >= ev.at))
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

commit;
