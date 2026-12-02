CREATE OR REPLACE FUNCTION billing.delete_due(p_at timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare
  p record;
  ps jsonb;
  deleted bigint[] := '{}';
  emptied bigint[] := '{}';
  held bigint[] := '{}';
  busy bigint[] := '{}';
  let_go bigint[] := '{}';
  counts jsonb;
  out jsonb;
  now_at timestamptz;
begin
  if not billing.is_live() then return jsonb_build_object('live', false); end if;
  if not private.jobs_on() then return jsonb_build_object('off', true); end if;   -- a restored copy deletes nothing (0339)
  if not pg_try_advisory_xact_lock(hashtext('billing.delete_due')) then return jsonb_build_object('busy', true); end if;
  for p in select pp.id from plants.plant_info pp left join billing.plant_facts f on f.plant = pp.id
            where f.history_purged_at is null order by pp.id loop
    ps := billing.plant_state(p.id, p_at);
    continue when ps->>'delete_at' is null or (ps->>'delete_at')::timestamptz > p_at;
    -- a plant being written now is left for the next run
    perform 1 from plants.plant_info where id = p.id for update skip locked;
    if not found then busy := busy || p.id; continue; end if;
    -- the clock moved while the job ran: one time from here on, after the lock, for every
    -- check and the delete itself; a seat opened since the job started keeps the plant
    now_at := greatest(p_at, clock_timestamp());
    ps := billing.plant_state(p.id, now_at);
    continue when ps->>'delete_at' is null or (ps->>'delete_at')::timestamptz > now_at;
    continue when exists (select 1 from billing.seats s where s.plant = p.id and s.closed_at is null and s.chosen_at > p_at);
    if billing.payment_hold(p.id, now_at) then held := held || p.id; continue; end if;
    -- the full routine every time; what went is read from its counts
    counts := billing.purge_now(p.id, now_at);
    continue when counts is null;
    if exists (select 1 from jsonb_each_text(counts) c where c.value::bigint > 0) then deleted := deleted || p.id;
    else emptied := emptied || p.id; end if;
  end loop;
  -- SOLAR-749: a plant whose readings went earlier and that nobody keeps now (its last login, share
  -- or account is gone) goes through the same run, which deletes its settings. Under the plant's
  -- lock, as above: a plant with a link or a choice under way is left for the next run.
  for p in select u as id from plants.unkept() u
            where coalesce(public.cfg('LET_GO_ON'), 0) = 1 and not private.history_deleting(u) order by 1 loop
    perform 1 from plants.plant_info where id = p.id for update skip locked;
    if not found then busy := busy || p.id; continue; end if;
    continue when not exists (select 1 from plants.unkept(p.id));
    insert into private.history_delete_queue (plant_id, queued_at) values (p.id, clock_timestamp())
    on conflict (plant_id) do nothing;
    let_go := let_go || p.id;
  end loop;
  out := jsonb_build_object('deleted', to_jsonb(deleted), 'empty', cardinality(emptied),
                            'held', to_jsonb(held), 'busy', to_jsonb(busy), 'let_go', to_jsonb(let_go));
  perform billing.heartbeat('delete', p_at, out);
  return out;
end $function$;
