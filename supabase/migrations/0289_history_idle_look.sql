-- SOLAR-686 follow-up: an idle History worker looks again only for work it can hand out. The next
-- step due counts plants Billing reads now (as history.take does); due days of a plant nobody
-- reads (a free week over, unpaid) wait without making the worker look again every 5 s. And
-- nothing due is null, not 0: 0 kept the worker looking every 5 s for 30 s each minute.
begin;
set local lock_timeout = '5s';

CREATE OR REPLACE FUNCTION history.next_due(p_at timestamp with time zone DEFAULT now())
 RETURNS integer
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  with r as (select distinct rr.plant from billing.reading_routes(p_at) rr),
  n as (select least(
           (select min(i.next_at) from history.imports i
             where i.status = 'open' and i.started_at is not null and i.plant in (select r.plant from r)),
           (select min(d.due_at) from history.days d
             where d.status = 'queued' and d.import is null and (d.claimed_until is null or d.claimed_until <= p_at)
               and d.plant in (select r.plant from r)),
           (select min(t.due_at) from history.totals t
             where (t.claimed_until is null or t.claimed_until <= p_at) and t.plant in (select r.plant from r))) as at)
  -- null when nothing is due (greatest(0, null) would read 0: due now, and the worker looked again
  -- every 5 s for nothing)
  select case when n.at is null then null else greatest(0, ceil(extract(epoch from n.at - p_at)))::integer end from n
$function$;

commit;
