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
