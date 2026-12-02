-- SOLAR-759: each new failed refund, stuck payment or other money alert is mailed once. job-check
-- gives each item a check of its own (private.job_checks), so 0330's one mail per failing check is
-- now one per item, whatever older ones are still open. billing.alerts names each item's own id.

begin;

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
     where r.status = 'failed' or (r.status = 'sending' and r.tries > 1)
        or (r.status in ('due', 'sending') and r.created_at <= p_at - interval '26 hours')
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

CREATE OR REPLACE FUNCTION public.job_check_save(p_changes jsonb)
 RETURNS void
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
  insert into private.job_checks as t (name, failing, since, detail)
  select x.name, x.failing, now(), x.detail
    from jsonb_to_recordset(coalesce(p_changes, '[]')) as x(name text, failing boolean, detail jsonb)
   where x.name is not null and x.failing is not null
  on conflict (name) do update set failing = excluded.failing, since = excluded.since, detail = excluded.detail
  -- two runs at once both see the flip: the second must not make it a new failure (SOLAR-758)
  where t.failing is distinct from excluded.failing;
  -- a listed item's own check (billing:refund_failed#..., SOLAR-759) goes a month after it cleared
  with gone as (
    delete from private.job_checks where name like '%#%' and not failing and since < now() - interval '30 days' returning name)
  delete from private.error_mailed m using gone where m.fn = 'check' and m.kind = gone.name;
$function$;

commit;
