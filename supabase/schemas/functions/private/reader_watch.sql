CREATE OR REPLACE FUNCTION private.reader_watch(p_at timestamp with time zone DEFAULT now())
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  m timestamptz := date_trunc('minute', p_at);
  target timestamptz;
  early boolean;
  n_shards int;
  g record;
  n int := 0;
begin
  -- From 8 s to 45 s: a group not started for this minute is called again, now (R22), an arrived
  -- one too: its run died while it waited; again 10 s later while none has started. From 56 s: a group whose call for the next minute has
  -- not arrived is called once more, with its planned delay, still ahead of the minute (SOLAR-711).
  -- Whichever run claims the minute first reads it; the other stops (poll_run_started).
  if p_at >= m + interval '8 seconds' and p_at < m + interval '45 seconds' then
    target := m; early := false;
  elsif p_at >= m + interval '56 seconds' then
    target := m + interval '1 minute'; early := true;
  else
    return 0;
  end if;
  -- the groups as this minute's runs numbered them, a started run's first (its plan is the one claims
  -- accept), so a count that changed since names the same groups
  n_shards := coalesce((select max(x.shards) from private.reader_starts x where x.minute = target and x.started_at is not null),
                       (select max(x.shards) from private.reader_starts x where x.minute = target),
                       (select max(ps.shards) from private.poll_shards() ps), 0);
  for g in select s, coalesce((select ps.delay_ms from private.poll_shards() ps where ps.shard = s and ps.shards = n_shards), 0) as delay_ms
             from generate_series(0, n_shards - 1) s loop
    insert into private.reader_starts as r (minute, shard, shards, recalled_at)
    select target, g.s, n_shards, p_at
     where not exists (select 1 from private.reader_starts x where x.minute = target and x.shard = g.s)
    on conflict (minute, shard) do nothing;
    -- not started by 8 s, arrived or not; again each 10 s while not started
    if not found and not early then
      update private.reader_starts x set recalled_at = p_at
       where x.minute = target and x.shard = g.s and x.started_at is null
         and (x.recalled_at is null or x.recalled_at <= p_at - interval '10 seconds');
    end if;
    if found then
      perform private.call_fn('poll', jsonb_build_object('shard', g.s, 'shards', n_shards,
                                                         'delay_ms', case when early then g.delay_ms else 0 end,
                                                         -- 'early', not true: a poll deployed before 0305 reads
                                                         -- it as a plain call for the minute now, which it
                                                         -- may not claim, so it stops (the release window)
                                                         'recall', case when early then to_jsonb('early'::text) else to_jsonb(true) end,
                                                         'ts', extract(epoch from target)::bigint), 55000);
      n := n + 1;
    end if;
  end loop;
  if extract(minute from m) = 0 and not early and p_at < m + interval '13 seconds' then
    delete from private.reader_starts where minute < m - interval '2 days';
  end if;
  return n;
end $function$;
