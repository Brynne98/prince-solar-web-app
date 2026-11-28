-- SOLAR-703: job-check's hourly billing_alerts pass ran past the API's 8 s on production from
-- 27 Nov 13:37 (3.2 s of has_history over 45 plants, then the rest). billing.has_history was a SQL
-- function with a generic plan that read each readings day partition end to end for a plant with
-- no rows (2.3 s a plant); it now checks the plant-keyed tables first and readings with the plant
-- id in the query (45 plants: 3,193 ms -> 322 ms, read-only on production). billing.alerts runs
-- the history checks only on the plants its cheap tests leave.

CREATE OR REPLACE FUNCTION billing.has_history(p_plant bigint)
 RETURNS boolean
 LANGUAGE plpgsql
 STABLE
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
declare b boolean;
begin
  if p_plant is null then return false; end if;
  -- the tables keyed on the plant first; readings last, with the plant id written into the query.
  -- As a parameter the plan was generic and read each day partition end to end for a plant with
  -- no rows: 2.3 s a plant, and billing_alerts ran past its 8 s every hour (SOLAR-703).
  if exists (select 1 from public.agg_minute where plant_id = p_plant)
     or exists (select 1 from public.agg_5m where plant_id = p_plant)
     or exists (select 1 from public.plant_energy where plant_id = p_plant)
     or exists (select 1 from public.inverter_history where plant_id = p_plant)
     or exists (select 1 from public.grid_off where plant_id = p_plant) then
    return true;
  end if;
  execute format('select exists (select 1 from public.readings where plant_id = %s)', p_plant) into b;
  return b;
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
    select jsonb_build_object('kind', 'refund_failed', 'ref', r.reference, 'tries', r.tries, 'error', r.last_error)
      from billing.refunds r where r.status = 'failed'
    union all
    -- 0272: emails wait in msg.outbox (both lanes). Late is from the event's due_at: a retry
    -- moves not_before on, so a row that keeps failing would never look an hour late. A "back"
    -- held for its "down" is not stuck; a stuck "down" counts on its own. Leased rows count.
    select jsonb_build_object('kind', 'outbox_backlog', 'ref', 'msg_email', 'waiting', count(*), 'oldest_due', min(q.due_at))
      from msg.outbox o join public.email_queue q on q.id = o.event_id
     where o.channel = 'email' and o.status = 'queued' and q.due_at <= p_at - interval '1 hour'
       and (q.pair_key is null or msg.email_down_state(q.user_id, q.pair_key) is distinct from 'wait')
    having count(*) > 0
    union all
    select jsonb_build_object('kind', 'outbox_backlog', 'ref', 'billing_outbox', 'waiting', count(*), 'oldest_due', min(o.not_before))
      from billing.outbox o where o.status = 'queued' and o.not_before <= p_at - interval '1 hour'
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
