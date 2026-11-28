CREATE OR REPLACE FUNCTION private.reader_watch(p_at timestamp with time zone DEFAULT now())
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  m timestamptz := date_trunc('minute', p_at);
  s record;
  n int := 0;
begin
  -- a group the reader has not started by 8 s past the minute is called once more, so its plants
  -- are saved by about 15 s, before any page's second ask (12-42 s, again 5 s later; R22). The
  -- save is safe twice: readings last-write-wins, agg_minute first-write-wins (SOLAR-690).
  if p_at < m + interval '8 seconds' or p_at >= m + interval '45 seconds' then return 0; end if;
  for s in select * from private.poll_shards() loop
    insert into private.reader_starts as r (minute, shard, recalled_at)
    select m, s.shard, p_at
     where not exists (select 1 from private.reader_starts x where x.minute = m and x.shard = s.shard)
    on conflict (minute, shard) do nothing;
    if found then
      perform private.call_fn('poll', jsonb_build_object('shard', s.shard, 'shards', s.shards, 'delay_ms', 0,
                                                         'recall', true), 55000);
      n := n + 1;
    end if;
  end loop;
  if extract(minute from m) = 0 and p_at < m + interval '13 seconds' then
    delete from private.reader_starts where minute < m - interval '2 days';
  end if;
  return n;
end $function$;
