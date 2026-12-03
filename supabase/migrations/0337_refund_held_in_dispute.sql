-- SOLAR-766: a refund owed on a disputed payment waits (refund_held, in the claim every send takes).
-- Won: it goes. Lost: the bank's money counts towards it, so only the rest goes, or it closes as paid
-- back by the bank, and no bill is made for money we owed anyway. A refund already sent is asked
-- about; if both went, what is over the payment is billed. Held ones are an alert of their own.

begin;

alter table billing.refunds drop constraint refunds_status_check;
alter table billing.refunds add constraint refunds_status_check
  check (status in ('due', 'sending', 'pending', 'processed', 'failed', 'closed'));
alter table billing.refunds
  add column dispute_open boolean not null default false,   -- only with no attempt to carry it (unknown_account)
  add column bank_back    jsonb not null default '{}';      -- dispute id: what the bank took back before this was known to have gone
create index refunds_bank_back on billing.refunds (next_try_at) where status = 'pending' and bank_back <> '{}';

CREATE OR REPLACE FUNCTION billing.refund_held(r billing.refunds)
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO 'billing', 'pg_temp'
AS $function$
  -- The bank may take this payment's money back, or took it and the owner is billed for it: a refund
  -- now would pay twice (SOLAR-766). By this payment only. A card check's is never held.
  select r.reason not in ('manual', 'card_check')
     and (r.dispute_open
          or exists (select 1 from billing.payment_attempts pa where pa.id = r.attempt and pa.dispute_open)
          or exists (select 1 from billing.invoices i where i.kind = 'owed' and i.status = 'open'
                        and i.period_key like 'owed:' || r.attempt || ':%'))
$function$;

CREATE OR REPLACE FUNCTION billing.refund_sendable(r billing.refunds, p_at timestamp with time zone)
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO 'billing', 'pg_temp'
AS $function$
  -- no request of it may still be on its way (the claim), no dispute holds it, and it is owed, failed or
  -- was left half sent. One sent before the bank took money back is claimed too, to ask how it ended.
  select r.reason <> 'manual' and (r.claimed_until is null or r.claimed_until <= p_at)
     and (r.status = 'sending' or ((r.status in ('due', 'failed') or (r.status = 'pending' and r.bank_back <> '{}'))
                                   and (r.next_try_at is null or r.next_try_at <= p_at)))
     and not billing.refund_held(r)
$function$;

CREATE OR REPLACE FUNCTION billing.claim_refund(p_refund uuid, p_at timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare r billing.refunds; ask boolean;
begin
  -- The one claim every refund request takes just before it goes (SOLAR-765): at once or from the
  -- daily job. Null: another request holds it, or nothing is left to send. The row is locked first
  -- and judged after, so of two at once the second sees the first's claim.
  select * into r from billing.refunds where id = p_refund for update;
  if not found or not billing.refund_sendable(r, p_at) then return null; end if;
  -- tried before, disputed, or some of it went back by hand: the card service is asked what it holds first
  ask := r.status <> 'due' or r.tries > 0 or r.bank_back <> '{}'
      or exists (select 1 from billing.payment_attempts pa where pa.id = r.attempt and pa.dispute_status is not null)
      or exists (select 1 from billing.refunds x where x.reference = r.reference and x.reason = 'manual');
  update billing.refunds set status = 'sending', claimed_until = p_at + interval '10 minutes', tries = tries + 1, updated_at = p_at
   where id = r.id returning * into r;
  return jsonb_build_object('refund', r.id, 'reference', r.reference, 'amount_minor', r.amount_minor, 'try', r.tries, 'ask', ask);
end $function$;

CREATE OR REPLACE FUNCTION billing.refund_checked(p_refund uuid, p_try integer, p_paid bigint, p_listed jsonb, p_at timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare
  r billing.refunds;
  back bigint;
  stuck boolean;
  done boolean;
  bank bigint;     -- what the bank took back (record_dispute)
  att billing.payment_attempts;
  inv billing.invoices;
  tagged bigint;   -- the list's refunds made by a dispute
  mine record;
begin
  -- What the card service holds for the payment (paid: the sum; listed: its refunds, {id, amount, status, dispute}).
  -- Ours is always the whole payment or the rest, so what is not on its way back is what to send:
  -- {send}. None left: ours went (or it all went by hand); recorded, {} back, nothing is sent.
  perform billing.lock_account(rf.account) from billing.refunds rf where rf.id = p_refund and rf.account is not null;   -- lock order: account first
  select * into r from billing.refunds where id = p_refund for update;
  if not found or r.status <> 'sending' or r.tries <> p_try then return '{}'; end if;
  -- only a failed refund's money stays here; needs-attention still goes out once its details are in
  select coalesce(sum(x.amount) filter (where x.dispute is not true), 0),
         coalesce(sum(x.amount) filter (where x.dispute), 0), coalesce(bool_or(x.status = 'needs-attention'), false),
         coalesce(bool_and(x.status = 'processed'), true) into back, tagged, stuck, done
    from jsonb_to_recordset(p_listed) x(amount bigint, status text, dispute boolean) where x.status <> 'failed';
  -- a dispute opened while the card service was asked: back to waiting
  if billing.refund_held(r) then
    update billing.refunds set status = case when provider_refund_id is null then 'due' else 'pending' end, claimed_until = null, updated_at = p_at where id = r.id;
    return '{}';
  end if;
  bank := (select coalesce(sum(v::bigint), 0) from jsonb_each_text(r.bank_back) e(k, v));
  -- money a dispute took that no notice told us of: nothing is sent on it
  if tagged > bank + (select coalesce(sum(i.amount_minor), 0) from billing.invoices i
                       where i.kind = 'owed' and i.period_key like 'owed:' || r.attempt || ':%') then
    update billing.refunds set status = 'failed', last_error = 'a dispute took money back with no notice', claimed_until = null,
                               next_try_at = p_at + interval '1 hour', updated_at = p_at where id = r.id;
    return '{}';
  end if;
  if back + bank < p_paid then
    update billing.refunds set amount_minor = p_paid - back - bank, provider_refund_id = null,
                               failed_ids = array(select x.id from jsonb_to_recordset(p_listed) x(id text, status text) where x.status = 'failed'
                                 and not exists (select 1 from billing.refunds o where o.provider_refund_id = x.id and o.id <> r.id))
     where id = r.id;
    return jsonb_build_object('send', p_paid - back - bank);
  end if;
  select x.* into mine from jsonb_to_recordset(p_listed) x(id text, amount bigint, status text, dispute boolean)
   where x.status <> 'failed' and x.dispute is not true
     and not exists (select 1 from billing.refunds o where o.provider_refund_id = x.id and o.id <> r.id)
   order by (x.id = r.provider_refund_id) desc nulls last, x.id::bigint desc limit 1;
  update billing.refunds
     -- any part of it that needs attention keeps it open (alerted); all by hand but not all there yet: asked again
     set status = case when stuck then 'failed' when mine.id is null and not done then 'due'
                       when mine.id is null and back < p_paid then 'closed'
                       when bank > 0 and not done then 'pending'
                       when mine.id is null or mine.status = 'processed' then 'processed' else 'pending' end,
         last_error = case when stuck then 'needs attention at the card service' when mine.id is null and back < p_paid then 'paid back by the bank' when mine.id is null then 'refunded by hand' end,
         provider_refund_id = coalesce(mine.id, provider_refund_id), amount_minor = coalesce(mine.amount, amount_minor),
         claimed_until = null, next_try_at = case when stuck or (mine.id is null and not done) or (bank > 0 and (not done or mine.status <> 'processed')) then p_at + interval '1 hour' end, updated_at = p_at
   where id = r.id returning * into r;
  -- it went out after all and the bank took money back too: what went over the payment is owed, once
  if r.status = 'processed' and bank > 0 and back + bank > p_paid then
    select * into att from billing.payment_attempts where id = r.attempt;
    select * into inv from billing.invoices where id = att.invoice;
    if found then perform billing.money_back(att, inv, least(bank, back + bank - p_paid)::int, 'dispute_lost', 'refund:' || r.id, p_at); end if;
  end if;
  return '{}';
end $function$;

CREATE OR REPLACE FUNCTION billing.record_refund_event(p_reference text, p_status text, p_provider_id text, p_amount integer, p_reason text, p_at timestamp with time zone DEFAULT now(), p_provider_ref text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare
  st text := case lower(p_status) when 'processed' then 'processed' when 'failed' then 'failed'
                                  when 'needs-attention' then 'failed' else 'pending' end;
  r billing.refunds;
  att billing.payment_attempts;
  acc uuid;
begin
  select i.account into acc from billing.payment_attempts pa join billing.invoices i on i.id = pa.invoice where pa.reference = p_reference;
  if acc is not null then perform billing.lock_account(acc); end if;   -- lock order: account first
  -- a late notice of a try that failed and was sent again
  select * into r from billing.refunds where p_provider_id = any(failed_ids);
  if found then return to_jsonb(r); end if;
  -- events arrive out of order: processed is final, and a late pending does not undo failed
  update billing.refunds
     set status = case when status = 'processed' or (st = 'pending' and status in ('failed', 'sending'))
                            or (st = 'failed' and status = 'closed') then status
                       -- the bank took money back too: the job asks what went, then settles both (refund_checked)
                       when st = 'processed' and bank_back <> '{}' then 'pending' else st end,
         provider_refund_id = case when provider_refund_id = p_provider_ref then coalesce(p_provider_id, p_provider_ref)
                                   else coalesce(provider_refund_id, p_provider_id, p_provider_ref) end,
         amount_minor = coalesce(amount_minor, p_amount),
         last_error = case when st = 'failed' and status not in ('processed', 'closed') then p_reason else last_error end,
         next_try_at = case when status = 'processed' or (st = 'failed' and status = 'closed') then null
                            -- 10 minutes: the check that mails it runs every 5 (SOLAR-759)
                            when st = 'failed' and reason <> 'manual' then p_at + interval '10 minutes'
                            when st = 'pending' and status in ('failed', 'sending') then next_try_at else null end,
         updated_at = p_at
   where (p_provider_id is not null and provider_refund_id = p_provider_id)
      -- told by its reference before its id: the same refund
      or (p_provider_ref is not null and provider_refund_id = p_provider_ref)
      or (reference = p_reference and reason <> 'manual' and (provider_refund_id is null or p_provider_id is null)
          and not exists (select 1 from billing.refunds x where x.provider_refund_id = coalesce(p_provider_id, p_provider_ref))
          -- one not sent while its payment is disputed: it can be the dispute's own money back
          and (status = 'pending' or not exists (select 1 from billing.payment_attempts pa where pa.id = refunds.attempt and pa.dispute_status is not null))
          -- a part refund made by hand is not ours: ours is the whole payment, or the rest
          and (p_amount is null
               or case when reason in ('wrong_amount', 'unknown_account') then status in ('sending', 'pending')
                       else p_amount = coalesce(amount_minor, (select pa.amount_minor from billing.payment_attempts pa where pa.id = refunds.attempt), p_amount) end))
  returning * into r;
  if found then return to_jsonb(r); end if;
  select * into att from billing.payment_attempts where reference = p_reference;
  select i.account into acc from billing.invoices i where i.id = att.invoice;
  insert into billing.refunds (attempt, reference, account, amount_minor, currency, reason, status, last_error,
                               provider_refund_id, created_at, updated_at)
  values (att.id, p_reference, acc, p_amount, att.currency, 'manual', st, case when st = 'failed' then p_reason end,
          coalesce(p_provider_id, p_provider_ref), p_at, p_at)
  returning * into r;
  return to_jsonb(r);
end $function$;

CREATE OR REPLACE FUNCTION billing.record_dispute(p_reference text, p_event text, p_status text, p_lost boolean, p_amount integer, p_at timestamp with time zone DEFAULT now(), p_dispute_id text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare
  att billing.payment_attempts;
  inv billing.invoices;
  o billing.old_references;
  resolve boolean := p_event = 'charge.dispute.resolve';
  rf billing.refunds;
begin
  select * into att from billing.payment_attempts where reference = p_reference;
  if not found then
    -- an old paid charge kept only as a reference (copy_from_old, past 120 days): its bill and
    -- try come back from the copied record, so an open dispute blocks a delete and a lost one
    -- is owed. No plan link: the period it paid for is long over.
    select * into o from billing.old_references where reference = p_reference and status = 'paid' and account is not null
       and kind is not null and amount_minor is not null and (kind = 'card_check' or plan is not null);
    if not found then
      -- a payment of no account we hold, owed back (unknown_account): the refund itself keeps the dispute
      update billing.refunds set dispute_open = not resolve, updated_at = p_at,
             bank_back = case when resolve and p_lost and coalesce(p_amount, amount_minor) is not null
                              then (bank_back - 'dispute') || jsonb_build_object(coalesce(p_dispute_id, 'dispute'), coalesce(p_amount, amount_minor)) else bank_back end
       where reference = p_reference and reason not in ('manual', 'card_check', 'reversed') and attempt is null;
      return jsonb_build_object('action', case when found then 'recorded' else 'ignored' end);
    end if;
    perform billing.lock_account(o.account);
    select * into att from billing.payment_attempts where reference = p_reference;
    if not found then
      insert into billing.invoices (account, kind, status, plan, interval, amount_minor, currency, created_at, paid_at)
      values (o.account, o.kind, 'paid', o.plan, o.interval, o.amount_minor, 'ZAR', o.settled_at, o.settled_at)
      returning id into inv.id;
      insert into billing.payment_attempts (invoice, reference, provider, channel, amount_minor, currency, status,
                                            gateway_response, created_at, settled_at)
      values (inv.id, p_reference, 'paystack', coalesce(o.channel, 'card_page'), o.amount_minor, 'ZAR', 'success',
              'copied: paid before the switch-over (restored for a dispute)', o.settled_at, o.settled_at)
      returning * into att;
    end if;
  end if;
  select * into inv from billing.invoices where id = att.invoice;
  if inv.account is not null then perform billing.lock_account(inv.account); end if;
  select * into inv from billing.invoices where id = att.invoice;
  select * into att from billing.payment_attempts where id = att.id for update;
  -- final per dispute: the same dispute again changes nothing; a new dispute (another id) on
  -- the same payment is its own
  if att.dispute_resolved_at is not null and not att.dispute_open
     and (p_dispute_id is null or p_dispute_id is not distinct from att.dispute_id) then
    return jsonb_build_object('action', 'again', 'status', att.dispute_status);
  end if;
  update billing.payment_attempts
     set dispute_status = coalesce(p_status, p_event), dispute_id = coalesce(p_dispute_id, dispute_id),
         dispute_open = not resolve, dispute_resolved_at = case when resolve then p_at end
   where id = att.id
  returning * into att;
  if inv.account is not null then
    perform billing.log_event(inv.account, p_at, 'paystack', 'dispute', null,
                              jsonb_build_object('reference', p_reference, 'dispute', p_dispute_id, 'event', p_event,
                                                 'status', p_status, 'lost', p_lost));
    -- open while any dispute on this payment is: one with a notice and no resolve (a dispute id is
    -- final once resolved, so a late notice of it changes nothing), and no resolve with no id after it
    update billing.payment_attempts set dispute_open = exists (
      select 1 from billing.account_events e
       where e.account = inv.account and e.kind = 'dispute' and e.after->>'reference' = p_reference
         and e.after->>'event' <> 'charge.dispute.resolve'
         and not exists (select 1 from billing.account_events r
                          where r.account = e.account and r.kind = 'dispute' and r.after->>'reference' = p_reference
                            and r.after->>'event' = 'charge.dispute.resolve'
                            and ((e.after->>'dispute' is not null and r.after->>'dispute' = e.after->>'dispute')
                                 or (r.after->>'dispute' is null and (r.at, r.id) > (e.at, e.id)))))
     where id = att.id
    returning * into att;
  end if;
  if not (resolve and coalesce(p_lost, false)) then return jsonb_build_object('action', 'recorded'); end if;
  -- A refund of this payment is owed and not known to have gone (SOLAR-766): the bank's money counts
  -- towards it, nothing is owed. refund_checked sends the rest or closes it; one that went out after
  -- all is billed then (refund_over).
  select * into rf from billing.refunds where reference = p_reference and reason not in ('manual', 'card_check', 'reversed') for update;
  -- told with no id and with one: one loss
  if p_dispute_id is null and rf.bank_back <> '{}' then return jsonb_build_object('action', 'again'); end if;
  if found and (rf.bank_back ? coalesce(p_dispute_id, 'dispute') or rf.status not in ('processed', 'closed')) then
    update billing.refunds set bank_back = jsonb_build_object(coalesce(p_dispute_id, 'dispute'), coalesce(p_amount, att.amount_minor)) || (bank_back - 'dispute'),
                               next_try_at = null, updated_at = p_at
     where id = rf.id and status not in ('processed', 'closed');
    return jsonb_build_object('action', 'refund_counted');
  end if;
  return billing.money_back(att, inv, p_amount, 'dispute_lost', coalesce(p_dispute_id, 'dispute'), p_at);
end $function$;

CREATE OR REPLACE FUNCTION billing.run(p_at timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare
  r record;
  one jsonb;
  charges jsonb := '[]';
  steps jsonb := '{}';
  verify jsonb;
  refunds jsonb;
begin
  if not pg_try_advisory_xact_lock(hashtext('billing.run')) then return jsonb_build_object('busy', true); end if;
  -- the way back from the switch is under way (billing.pause_payments): nothing is charged
  lock table billing.payments_pause in share mode;
  if exists (select 1 from billing.payments_pause) then return jsonb_build_object('busy', true); end if;
  -- Nothing is failed here without asking Paystack: a try with no answer is verified (below), and
  -- only the card service's final answer settles a saved-card charge, however long (B16; alerted
  -- as attempt_pending). Every change to a try goes through apply_payment under its account lock.
  -- tries whose lease ran out: the card service is asked before anything new is charged
  select coalesce(jsonb_agg(reference order by verify_unanswered_at nulls first, created_at), '[]') into verify from (
    select reference, created_at, verify_unanswered_at from billing.payment_attempts
     where status in ('created', 'pending', 'unknown') and claimed_until <= p_at
     -- tries the card service did not answer last time go to the back, so they cannot starve the rest
     order by verify_unanswered_at nulls first, created_at limit 200) v;
  for r in select id from billing.subscriptions where status in ('active', 'past_due') order by account loop
    exit when jsonb_array_length(charges) >= 300;
    one := billing.run_one(r.id, p_at);
    continue when one is null;
    steps := jsonb_set(steps, array[one->>'step'], to_jsonb(coalesce((steps->>(one->>'step'))::int, 0) + 1));
    if one ? 'charge' then charges := charges || jsonb_build_array(one->'charge'); end if;
  end loop;
  -- refunds still to send: only named here, each claimed just before it is sent (claim_refund)
  select coalesce(jsonb_agg(jsonb_build_object('refund', id, 'reference', reference, 'amount_minor', amount_minor)), '[]') into refunds from (
    select r2.id, r2.reference, r2.amount_minor from billing.refunds r2
     where (r2.status in ('due', 'failed', 'sending') or (r2.status = 'pending' and r2.bank_back <> '{}')) and billing.refund_sendable(r2, p_at)
     order by r2.next_try_at nulls first, r2.created_at limit 200) x;
  return jsonb_build_object('verify', verify, 'charges', charges, 'refunds', refunds, 'steps', steps);
end $function$;

CREATE OR REPLACE FUNCTION billing.alerts(p_at timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'billing', 'pg_temp'
AS $function$
  select coalesce(jsonb_agg(a order by a->>'kind', a->>'ref'), '[]'::jsonb) from (
    select jsonb_build_object('kind', 'attempt_pending', 'ref', pa.reference, 'since', pa.created_at, 'status', pa.status) a
      from billing.payment_attempts pa
     where pa.status in ('created', 'pending', 'unknown') and pa.created_at <= p_at - interval '1 hour'
    union all
    select jsonb_build_object('kind', 'refund_failed', 'ref', r.reference, 'id', r.id, 'tries', r.tries, 'error', r.last_error)
      from billing.refunds r
     -- one being sent again is still the failed one (SOLAR-759); owed over a day: the job never sent it
     where (r.status = 'failed' or (r.status = 'sending' and (r.tries > 1 or r.last_error is not null))
            or (r.status in ('due', 'sending') and r.created_at <= p_at - interval '26 hours'))
       and not billing.refund_held(r)
    union all
    -- owed, and held by a dispute on its payment (SOLAR-766)
    select jsonb_build_object('kind', 'refund_held', 'ref', r.reference, 'id', r.id, 'since', r.created_at)
      from billing.refunds r where r.status in ('due', 'failed', 'sending', 'pending') and billing.refund_held(r)
    union all
    -- 0272: emails wait in msg.outbox (both lanes). Late is from the event's due_at: a retry
    -- moves not_before on, so a row that keeps failing would never look an hour late. A "back"
    -- held for its "down", or held by billing (SOLAR-682), is not stuck; a stuck "down" counts on
    -- its own. Leased rows count.
    select jsonb_build_object('kind', 'outbox_backlog', 'ref', 'msg_email', 'waiting', count(*), 'oldest_due', min(q.due_at))
      from msg.outbox o join public.email_queue q on q.id = o.event_id
     where o.channel = 'email' and o.status = 'queued' and q.due_at <= p_at - interval '1 hour'
       and msg.email_guard(o) is distinct from 'wait'
    having count(*) > 0
    union all
    -- the history checks run on the few plants the cheap tests leave (materialized: pushed down into
    -- the plant scan they ran on every plant, 3 s of a pass with an 8 s limit, SOLAR-703)
    select jsonb_build_object('kind', 'history_unprotected', 'ref', c.id::text, 'delete_at', c.delete_at)
      from (select p.id, ps->'delete_at' delete_at
              from plants.plant_info p cross join lateral billing.plant_state(p.id, p_at) ps
              left join billing.plant_facts f on f.plant = p.id
             where f.history_purged_at is null and ps->>'delete_at' is not null
               and (ps->>'delete_at')::timestamptz <= p_at - interval '1 hour'
             offset 0) c
     where not billing.payment_hold(c.id, p_at) and billing.has_history(c.id)
    union all
    -- history no seat holds, the last seat closed over an hour ago: the delete job missed it
    select jsonb_build_object('kind', 'history_unprotected', 'ref', c.id::text, 'closed_at', c.closed_at)
      from (select p.id, max(se.closed_at) closed_at
              from plants.plant_info p join billing.seats se on se.plant = p.id
              left join billing.plant_facts f on f.plant = p.id
             where f.history_purged_at is null
               and not exists (select 1 from billing.seats o where o.plant = p.id and o.closed_at is null)
             group by p.id
            having max(se.closed_at) <= p_at - interval '1 hour'
            offset 0) c
     where not billing.payment_hold(c.id, p_at) and billing.has_history(c.id)
    union all
    -- more members on an offer than its cap: payments that landed after their place lapsed (SOLAR-683)
    select jsonb_build_object('kind', 'offer_over_cap', 'ref', o.code, 'members', count(distinct s.account), 'cap', o.max_members)
      from billing.offers o join billing.subscriptions s on s.offer = o.code
     where o.max_members is not null
       and not exists (select 1 from billing.accounts a join private.test_users t on t.user_id = a.user_id where a.id = s.account)
     group by o.code, o.max_members having count(distinct s.account) > o.max_members
    union all
    -- a notice stored but still not processed a day on: the job's replays failed too (SOLAR-683)
    select jsonb_build_object('kind', 'event_unprocessed', 'ref', e.event_type || ':' || e.entity_id, 'id', e.id, 'since', e.received_at,
                              'error', e.last_error)
      from billing.payment_events e
     where e.processed_at is null and e.received_at <= p_at - interval '1 day' and e.received_at > p_at - interval '30 days'
    union all
    select jsonb_build_object('kind', 'many_switches', 'ref', e.account::text, 'switches', count(*))
      from billing.account_events e
     where e.kind = 'set_chosen_plants' and e.at > p_at - interval '7 days' and e.at <= p_at
       and e.before->'plants' is distinct from e.after->'plants'
     group by e.account having count(*) > 6
    union all
    select jsonb_build_object('kind', 'job_quiet', 'ref', j.job, 'last_run_at', h.last_run_at)
      from billing.switch_over so
     cross join (values ('delete', interval '30 minutes'), ('history', interval '10 minutes'),
                        ('billing-run', interval '26 hours')) j (job, quiet)
      left join billing.job_heartbeats h on h.job = j.job
     -- the delete job counts only once started (billing.start_delete_job, DEPLOY.md step 7)
     where (j.job <> 'delete' or h.job is not null)
       and coalesce(h.last_run_at, so.switched_at) <= p_at - j.quiet
  ) x
$function$;

CREATE OR REPLACE FUNCTION billing.refund_rest(p_att billing.payment_attempts, p_account uuid, p_reason text, p_at timestamp with time zone)
 RETURNS uuid
 LANGUAGE plpgsql
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare rid uuid; left_minor bigint;
begin
  -- The refund a payment is owed; null when there is nothing to send. A refund of ours already on
  -- record for this try is the one (one made by hand is not: the rest goes back too): never a
  -- second, and no refund id back, so the caller sends nothing (one still owed goes with the
  -- daily job's refunds)
  rid := case when not exists (select 1 from billing.refunds rf where rf.attempt = p_att.id and rf.reason <> 'manual')
              then billing.refund_due(p_att.id, p_att.reference, p_account, p_att.currency, p_reason, p_at) end;
  -- what a hand refund already sent back is not asked for twice: the rest, or nothing
  left_minor := p_att.amount_minor - (select coalesce(sum(rf.amount_minor), 0) from billing.refunds rf
                                       where rf.attempt = p_att.id and rf.reason = 'manual' and rf.status <> 'failed');
  -- (another sum was taken than asked: left whole, the claim asks the card service what is left)
  if rid is not null and p_reason <> 'wrong_amount' and left_minor < p_att.amount_minor then
    if left_minor > 0 then
      update billing.refunds set amount_minor = left_minor where id = rid and status = 'due';
    -- not all of it there yet: left due, the claim asks the card service
    -- (disputed: what reads as by hand can be the bank's)
    elsif p_att.dispute_status is null
          and not exists (select 1 from billing.refunds rf where rf.attempt = p_att.id and rf.reason = 'manual' and rf.status = 'pending') then
      update billing.refunds set status = 'processed', last_error = 'refunded by hand', updated_at = p_at
       where id = rid and status = 'due';
      rid := null;
    end if;
  end if;
  return rid;
end $function$;

CREATE OR REPLACE FUNCTION billing.refund_due(p_attempt uuid, p_reference text, p_account uuid, p_currency text, p_reason text, p_at timestamp with time zone)
 RETURNS uuid
 LANGUAGE plpgsql
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare rid uuid; e record;
begin
  insert into billing.refunds (attempt, reference, account, currency, reason, status, created_at, updated_at)
  values (p_attempt, p_reference, p_account, p_currency, p_reason, 'due', p_at, p_at)
  on conflict (reference) where reason <> 'manual' do nothing
  returning refunds.id into rid;
  -- a payment of no account we hold: a dispute told before it was owed back found nothing to keep it on
  if rid is not null and p_attempt is null then
    for e in select * from billing.payment_events pe where pe.event_type like 'charge.dispute.%'
                and pe.payload->'data'->'transaction'->>'reference' = p_reference order by pe.id loop
      perform billing.record_dispute(p_reference, e.event_type, e.status,
        e.event_type = 'charge.dispute.resolve' and (e.payload->'data'->>'status' = 'lost' or e.payload->'data'->>'resolution' = 'merchant-accepted'
          or coalesce((e.payload->'data'->>'refund_amount')::numeric, 0) > 0),
        nullif((e.payload->'data'->>'refund_amount')::numeric, 0)::int, p_at, e.payload->'data'->>'id');
    end loop;
  end if;
  if rid is null then select r.id into rid from billing.refunds r where r.reference = p_reference and r.reason <> 'manual'; end if;
  return rid;
end $function$;

-- a billing function from before 0335 beside this database: what it may send is claimed for it
CREATE OR REPLACE FUNCTION billing.refund_unclaimed(p_refund uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare r billing.refunds; att billing.payment_attempts; hand bigint;
begin
  -- For a billing function from before 0335 (the deploy gap, a rollback): it names no 'claims', sends
  -- what it is given and can't look anything up. Claimed here for it, and only when our own record
  -- says the sum: never tried, no dispute, no bank money, whole or the rest after the hand refunds on
  -- record. Anything else is null, so it waits for a function that claims (claim_refund).
  select * into r from billing.refunds where id = p_refund for update skip locked;
  if not found or not billing.refund_sendable(r, clock_timestamp()) then return null; end if;
  select * into att from billing.payment_attempts where id = r.attempt;
  hand := (select coalesce(sum(x.amount_minor), 0) from billing.refunds x where x.reference = r.reference and x.reason = 'manual' and x.status <> 'failed');
  if r.status <> 'due' or r.tries > 0 or r.bank_back <> '{}' or att.dispute_status is not null
     or exists (select 1 from billing.refunds x where x.reference = r.reference and x.reason = 'manual' and x.status <> 'failed' and x.amount_minor is null)
     or not (case when hand = 0 then r.amount_minor is null or att.id is null or r.amount_minor = att.amount_minor
                 else r.reason <> 'wrong_amount' and coalesce(r.amount_minor = att.amount_minor - hand, false) end) then
    return null;
  end if;
  update billing.refunds set status = 'sending', claimed_until = clock_timestamp() + interval '10 minutes', tries = tries + 1, updated_at = now()
   where id = r.id;
  return jsonb_build_object('refund', r.id, 'reference', r.reference, 'amount_minor', r.amount_minor);
end $function$;

CREATE OR REPLACE FUNCTION public.billing_v2(p_cmd text, p_args jsonb DEFAULT '{}'::jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare
  acc uuid;
  uid uuid;
  plant_list bigint[];
  mk text;
  out jsonb;
  one jsonb;
  x jsonb;
begin
  if p_args ? 'user' then
    select id into acc from billing.accounts where user_id = (p_args->>'user')::uuid;
    if acc is null and p_cmd <> 'delete_account' then
      mk := coalesce(p_args->>'market', (select min(code) from billing.markets having count(*) = 1));
      if mk is null then raise exception 'which market?' using errcode = '22023'; end if;
      insert into billing.accounts (user_id, market) values ((p_args->>'user')::uuid, mk)
      on conflict (user_id) do nothing;
      select id into acc from billing.accounts where user_id = (p_args->>'user')::uuid;
    end if;
  end if;
  if jsonb_typeof(p_args->'plants') = 'array' then
    plant_list := array(select jsonb_array_elements_text(p_args->'plants')::bigint);
  end if;
  if p_cmd = 'apply_payment' then
    -- for the billing function's counts: the user id, and for a first plan whether it is a return
    out := billing.apply_payment(p_args->>'reference', p_args->'tx');
    if p_args->'claims' is null and out->>'refund' is not null and (out->>'action' = 'refund' or out->>'kind' = 'card_check') then
      one := billing.refund_unclaimed((out->>'refund')::uuid);
      out := out || jsonb_build_object('refund', one->'refund', 'refund_minor', one->'amount_minor');
    end if;
    select a.user_id, a.id into uid, acc from billing.payment_attempts pa join billing.invoices i on i.id = pa.invoice
      join billing.accounts a on a.id = i.account where pa.reference = p_args->>'reference';
    if out->>'action' = 'applied' and out->>'kind' = 'purchase' then
      out := out || jsonb_build_object('days_since_plan',
        (select extract(day from now() - max(ended_at))::int from billing.subscriptions where account = acc and status = 'ended'));
    end if;
    return out || jsonb_build_object('user', uid);
  end if;
  if p_cmd = 'run' then
    out := billing.run();
    if p_args->'claims' is null and out ? 'refunds' then
      -- one a run: it sends the first it is given, whatever its time budget
      for x in select value from jsonb_array_elements(out->'refunds') loop
        one := billing.refund_unclaimed((x->>'refund')::uuid);
        exit when one is not null;
      end loop;
      out := out || jsonb_build_object('refunds', case when one is null then '[]' else jsonb_build_array(one) end);
    end if;
    return out;
  end if;
  return case p_cmd
    when 'account_state'    then billing.account_state(acc)
    when 'start_checkout'   then billing.start_checkout(acc, p_args->>'plan', p_args->>'interval', null, plant_list, p_due => (p_args->>'due')::int)
    when 'upgrade'          then billing.upgrade(acc, p_args->>'plan', null, plant_list, p_interval => p_args->>'interval', p_due => (p_args->>'due')::int)
    when 'quote'            then billing.quote(acc, p_args->>'plan', p_args->>'interval')
    when 'downgrade'        then billing.downgrade(acc, p_args->>'plan', null,
                                   array(select jsonb_array_elements_text(coalesce(p_args->'drop', '[]'))::bigint),
                                   p_interval => p_args->>'interval')
    when 'switch_interval'  then billing.switch_interval(acc, p_args->>'interval')
    when 'cancel'           then billing.cancel(acc)
    when 'undo_cancel'      then billing.undo_cancel(acc)
    when 'pay_now'          then billing.pay_now(acc)
    when 'start_card_check' then billing.start_card_check(acc)
    when 'delete_account'   then case when acc is null then jsonb_build_object('deleted', false) else billing.delete_account(acc) end
    when 'begin_attempt'    then billing.begin_attempt((p_args->>'invoice')::uuid, p_args->>'channel', now(), acc)
    when 'renewal_pages'    then billing.renewal_pages(acc)
    when 'verify_unanswered' then billing.verify_unanswered(p_args->>'reference')
    when 'attempt_page'     then coalesce(billing.attempt_page(p_args->>'reference', p_args->>'url'), '{}'::jsonb)
    when 'claim_refund'     then billing.claim_refund((p_args->>'refund')::uuid)
    when 'refund_checked'   then billing.refund_checked((p_args->>'refund')::uuid, (p_args->>'try')::int, (p_args->>'paid')::bigint, p_args->'listed')
    when 'record_refund'    then billing.record_refund((p_args->>'refund')::uuid, p_args->>'error', p_args->>'provider_id', now(), (p_args->>'try')::int)
    when 'record_refund_event' then billing.record_refund_event(p_args->>'reference', p_args->>'status', p_args->>'provider_id',
                                   (p_args->>'amount')::int, p_args->>'reason', now(), p_args->>'provider_ref')
    when 'record_dispute'   then billing.record_dispute(p_args->>'reference', p_args->>'event', p_args->>'status',
                                   (p_args->>'lost')::boolean, (p_args->>'amount')::int, now(), p_args->>'dispute_id')
    when 'event_begin'      then billing.event_begin(p_args->>'provider', p_args->>'type', p_args->>'entity', p_args->>'status', p_args->'payload')
    when 'event_done'       then (select '{}'::jsonb from (select billing.event_done((p_args->>'id')::bigint, p_args->>'error')) x)
    when 'events_to_replay' then billing.events_to_replay()
    -- who opened the try, and the bill it pays (the paid message and its count)
    when 'attempt_user'     then (select jsonb_build_object('user', a.user_id, 'kind', i.kind, 'plan', i.plan,
                                   'plan_name', i.plan_name, 'interval', i.interval,
                                   'changed', i.kind = 'renewal' and i.plan is distinct from
                                     (select x.plan from billing.invoices x where x.subscription = i.subscription
                                         and x.status = 'paid' and x.kind in ('purchase', 'renewal', 'upgrade')
                                         and x.id <> i.id and x.period_start < i.period_start
                                       order by x.period_start desc, x.paid_at desc limit 1))
                                   from billing.payment_attempts pa
                                   join billing.invoices i on i.id = pa.invoice join billing.accounts a on a.id = i.account
                                  where pa.reference = p_args->>'reference')
  end;
end $function$;

revoke all on function billing.refund_held(billing.refunds), billing.refund_unclaimed(uuid) from public, anon, authenticated;

-- and one it was given between 0335 and here, with no claim: held as 0335 holds those before it
update billing.refunds set tries = greatest(tries, 1), claimed_until = greatest(claimed_until, now() + interval '10 minutes')
 where status in ('due', 'failed', 'sending') and reason <> 'manual';

commit;
