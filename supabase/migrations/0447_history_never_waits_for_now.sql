-- SOLAR-935: two History writes waited for a plant's build lock ('plants.now', plants.now_save)
-- while holding rows (found in review of SOLAR-934, shown by scripts/history-now-lock-test.mjs):
-- - history.step_done (a refill day's end) held the day's row and built the answer: waiting for the
--   lock, or a build waiting for the plant's row, while a login removal held that row and waited for
--   the day, was "deadlock detected". It now only marks the plant due; the job builds it in the minute.
-- - plants.now_banked (history.bank_minutes) waited under the bank's 5 s lock_timeout: a build
--   holding the lock that long rolled the refill's minutes back. It now tries the lock; busy, the
--   plant is due now, and that next build sums today again (a block behind its kept sums was built
--   since, plants.now_build).
-- plants.now_due is the mark, out of plants.now_save_soon (SOLAR-934), which uses it.
-- Going back: step_done, now_banked and now_save_soon as 0446 left them, now_due dropped.

begin;
set local lock_timeout = '5s';

CREATE OR REPLACE FUNCTION plants.now_due(p_plant bigint)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare lt text := current_setting('lock_timeout');
begin
  -- the plant due now: plants.now_due_run builds it within the minute. Never waits for the build lock;
  -- waits for the row only while a build writes it (its last statement, then it commits), so that
  -- build's own due time cannot drop the mark; at most 500 ms, under the 1 s deadlock check, so this
  -- side gives up first in any cycle (the mark lost, nothing failed). A plant with no row yet is
  -- built by the job anyway (SOLAR-934, SOLAR-935)
  begin
    perform set_config('lock_timeout', '500ms', true);
    update plants.now set due_at = least(due_at, now()) where plant = p_plant;
    perform set_config('lock_timeout', lt, true);
  exception when lock_not_available then
    raise warning 'plants.now_due %: row busy, not marked due', p_plant;
  end;
end $function$;

revoke all on function plants.now_due(bigint) from public, anon, authenticated;

CREATE OR REPLACE FUNCTION plants.now_save_soon(p_plant bigint)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  -- builds the plant's answer now, or, while another build holds it, marks it due (plants.now_due)
  if pg_try_advisory_xact_lock(hashtext('plants.now'), hashtext(p_plant::text)) then
    perform plants.now_save(p_plant);
  else
    perform plants.now_due(p_plant);
  end if;
end $function$;


CREATE OR REPLACE FUNCTION plants.now_banked(p_plant bigint, p_rows jsonb, p_at timestamp with time zone)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  -- SOLAR-735: today's kept sums only grow forward. Minutes banked behind them (p_rows), whatever
  -- queued the refill and however its step ends, sum today again at once. The build's lock first, so
  -- no build moves the kept sums past these minutes between this look and the commit. Tried, never
  -- waited for while the bank holds the plant (SOLAR-935): another build holding it, the plant is due
  -- now, and that next build sums today again, as a block behind its kept sums was built since
  if not pg_try_advisory_xact_lock(hashtext('plants.now'), hashtext(p_plant::text)) then
    perform plants.now_due(p_plant);
    return;
  end if;
  if exists (select 1 from plants.now o, jsonb_array_elements(p_rows) r
              where o.plant = p_plant and (r->>'ts')::bigint < (o.sums->>'upto')::bigint
                and (r->>'ts')::bigint >= public.day_start_epoch_tz((o.sums->>'day')::date, plants.tz(p_plant))) then
    perform plants.now_save(p_plant, greatest(p_at, clock_timestamp()), true);
  end if;
end $function$;


CREATE OR REPLACE FUNCTION history.step_done(p_step text, p_id bigint, p_claim uuid, p_result text, p_note text DEFAULT NULL::text, p_at timestamp with time zone DEFAULT now(), p_calls integer DEFAULT NULL::integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  d history.days;
  t history.totals;
  imp bigint;
  wait_s int;
  pace int;
  done_n int;
  total_n int;
  nxt timestamptz;
begin
  if p_result not in ('ok', 'failed', 'throttled', 'wait', 'refused') then
    raise exception 'history.step_done: unknown result %', p_result;
  end if;
  if p_step = 'totals' then
    select * into t from history.totals where plant = p_id for update;
    if not found then return jsonb_build_object('status', 'gone'); end if;
    if t.claim is distinct from p_claim or t.claimed_until <= p_at then return jsonb_build_object('status', 'not_yours'); end if;
    perform history.spent(t.shard, t.calls, p_calls, p_at, t.taken_at);
    if p_result = 'throttled' then perform history.back_off(t.lane, p_at); end if;
    if p_result = 'ok' or (p_result = 'failed' and t.tries + 1 >= 3) then
      if p_result = 'ok' then perform history.lane_ok(t.lane); end if;
      delete from history.totals where plant = p_id;
      return jsonb_build_object('status', case when p_result = 'ok' then 'done' else 'given_up' end);
    end if;
    update history.totals
       set claim = null, claimed_until = null, note = coalesce(p_note, note),
           tries = tries + case when p_result = 'failed' then 1 else 0 end,
           due_at = p_at + case p_result when 'failed' then interval '1 minute' when 'wait' then interval '5 minutes' else interval '0' end
     where plant = p_id;
    return jsonb_build_object('status', 'queued');
  end if;

  imp := (select x.import from history.days x where x.id = p_id);
  if imp is not null then perform 1 from history.imports where id = imp for update; end if;
  select * into d from history.days where id = p_id for update;
  if not found or d.status <> 'queued' then return jsonb_build_object('status', coalesce(d.status, 'gone')); end if;
  if d.claim is distinct from p_claim or d.claimed_until <= p_at then return jsonb_build_object('status', 'not_yours'); end if;
  perform history.spent(d.shard, d.calls, p_calls, p_at, d.taken_at);
  -- SOLAR-778: an import day still waiting for inverter serials a day after the import started gives
  -- up, so an import that can't finish closes and the plant no longer reads "Setting up" for good.
  -- The 6-hourly check still queues the last 14 days' holes if serials turn up later.
  if p_result = 'wait' and exists (select 1 from history.imports i
                                    where i.id = d.import and i.started_at < p_at - interval '24 hours')
     -- serials the reader stored since the step looked: the day runs on its next try instead
     and not exists (select 1 from public.plant_inverters(d.plant)) then
    p_result := 'failed';
    p_note := coalesce(p_note, 'no inverter serials') || '; gave up after 24 h';
    d.tries := 2;
  end if;

  if p_result = 'throttled' then
    wait_s := history.back_off(d.lane, p_at);
    update history.days set claim = null, claimed_until = null, due_at = p_at + make_interval(secs => wait_s) where id = p_id;
  elsif p_result in ('wait', 'refused') then
    -- refused (a lost claim, a plant not read now, a call past the side-job window): due at the next
    -- minute's start, so that minute's window (20-40 s, SOLAR-790) can take it
    update history.days set claim = null, claimed_until = null, note = coalesce(p_note, note),
                            due_at = case when p_result = 'wait' then p_at + interval '5 minutes' else date_trunc('minute', p_at) + interval '1 minute' end
     where id = p_id;
    -- the plant waits, not just this day: its other days would meet the same answer
    update history.imports set next_at = case when p_result = 'wait' then p_at + interval '5 minutes' else date_trunc('minute', p_at) + interval '1 minute' end
     where id = d.import and status = 'open';
    return jsonb_build_object('status', 'queued');
  elsif p_result = 'failed' and d.tries + 1 < 3 then
    -- an extras day that lost only the grid endpoint: the next try asks that one alone (H12)
    update history.days set claim = null, claimed_until = null, tries = tries + 1, note = p_note, due_at = p_at + interval '1 minute',
                            grid_only = grid_only or coalesce(p_note like 'grid only:%', false)
     where id = p_id;
  else
    if p_result = 'ok' then perform history.lane_ok(d.lane); end if;
    update history.days set status = case when p_result = 'ok' then 'done' else 'given_up' end,
                            note = coalesce(p_note, note), claim = null, claimed_until = null, closed_at = p_at
     where id = p_id;
  end if;

  -- a refill day closed: "Fetching missing readings" and the gaps turn within the minute (SOLAR-705 D5):
  -- the plant due now, never built here while this holds the day (SOLAR-935: a build waiting for the
  -- plant's row, which a login removal holds while it waits for the day, was "deadlock detected")
  if d.why = 'gap' and p_result in ('ok', 'failed') then perform plants.now_due(d.plant); end if;

  if d.import is not null then
    select count(*) filter (where x.status <> 'queued'), count(*) into done_n, total_n from history.days x where x.import = d.import;
    if done_n = total_n then
      update history.imports set status = 'done', finished_at = p_at, next_at = null where id = d.import and status = 'open';
    else
      -- spread evenly (H4): the last step starts no earlier than the pace after the first
      select coalesce(min(a.pace_s), 0) into pace from history.import_accounts a where a.import = d.import and a.left_at is null;
      select greatest(i.started_at + make_interval(secs => pace::numeric * done_n / greatest(total_n - 1, 1)),
                      (select min(x.due_at) from history.days x where x.import = d.import and x.status = 'queued'))
        into nxt from history.imports i where i.id = d.import;
      update history.imports set next_at = greatest(nxt, p_at) where id = d.import and status = 'open';
    end if;
  end if;
  return jsonb_build_object('status', (select x.status from history.days x where x.id = p_id),
                            'next_at', (select i.next_at from history.imports i where i.id = d.import));
end $function$;

commit;
