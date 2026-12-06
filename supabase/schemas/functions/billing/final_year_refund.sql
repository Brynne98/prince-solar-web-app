CREATE OR REPLACE FUNCTION billing.final_year_refund(p_sub uuid, p_end timestamp with time zone)
 RETURNS uuid
 LANGUAGE sql
 STABLE
 SET search_path TO 'billing', 'pg_temp'
AS $function$
  -- SOLAR-831: a yearly plan ended early by hand: the newest hand refund (not failed or given up) of the
  -- paid payment for the year running at the plan's end (its invoice's period ends with the plan's), made
  -- on the day of the end p_end or after it (DEPLOY.md: the refund, then the end, on the end day): an
  -- earlier hand refund of the same payment is not this one. A year bought or renewed, not an upgrade's
  -- part-year charge, which ends with the plan too
  select r.id from billing.subscriptions sb
    join billing.invoices ri on ri.subscription = sb.id and ri.interval = 'year' and ri.period_end = sb.period_end
                           and ri.kind in ('purchase', 'renewal')
    join billing.payment_attempts pa on pa.invoice = ri.id and pa.status = 'success'
    join billing.refunds r on r.attempt = pa.id and r.reason = 'manual' and r.status not in ('failed', 'closed')
   where sb.id = p_sub and sb.interval = 'year' and r.created_at >= p_end - interval '1 day'
   order by r.created_at desc, r.id desc limit 1
$function$;
