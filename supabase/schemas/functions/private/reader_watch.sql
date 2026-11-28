CREATE OR REPLACE FUNCTION private.reader_watch(p_at timestamp with time zone DEFAULT now())
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  m timestamptz := date_trunc('minute', p_at);
  n_shards int;
  s int;
  n int := 0;
begin
  -- a group the reader has not started by 8 s past the minute is called once more, so its plants
  -- are saved by about 15 s, before any page's second ask (12-42 s, again 5 s later; R22). The
  -- late original, if it comes, stops (poll_run_started); the re-call carries its minute.
  if p_at < m + interval '8 seconds' or p_at >= m + interval '45 seconds' then return 0; end if;
  -- the groups as this minute's runs numbered them, so a count that changed since names the same groups
  n_shards := coalesce((select max(x.shards) from private.reader_starts x where x.minute = m),
                       (select max(ps.shards) from private.poll_shards() ps), 0);
  for s in select generate_series(0, n_shards - 1) loop
    insert into private.reader_starts as r (minute, shard, shards, recalled_at)
    select m, s, n_shards, p_at
     where not exists (select 1 from private.reader_starts x where x.minute = m and x.shard = s)
    on conflict (minute, shard) do nothing;
    if found then
      perform private.call_fn('poll', jsonb_build_object('shard', s, 'shards', n_shards, 'delay_ms', 0,
                                                         'recall', true, 'ts', extract(epoch from m)::bigint), 55000);
      n := n + 1;
    end if;
  end loop;
  if extract(minute from m) = 0 and p_at < m + interval '13 seconds' then
    delete from private.reader_starts where minute < m - interval '2 days';
  end if;
  return n;
end $function$;
