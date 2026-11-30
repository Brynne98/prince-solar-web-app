CREATE OR REPLACE FUNCTION plants.now_save(p_plant bigint, p_at timestamp with time zone DEFAULT now(), p_full boolean DEFAULT false, p_trends boolean DEFAULT true)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare o plants.now; n plants.now;
begin
  -- one build at a time per plant: the G3 counters count each minute once
  perform pg_advisory_xact_lock(hashtext('plants.now'), hashtext(p_plant::text));
  select * into o from plants.now where plant = p_plant;
  -- an answer built at a later moment is not overwritten by an older one (a job that began
  -- before a reading's save reaching the plant after it)
  if o.built_at > p_at then return o.answer; end if;
  n := plants.now_build(p_plant, o, p_at, p_full, p_trends);
  insert into plants.now values (n.*)
  on conflict (plant) do update set
    answer = excluded.answer, due_at = excluded.due_at, built_at = excluded.built_at, first_read = excluded.first_read,
    grid_on_at = excluded.grid_on_at, grid_on_from = excluded.grid_on_from, grid_off_n = excluded.grid_off_n,
    grid_seen_ts = excluded.grid_seen_ts, trends = excluded.trends, trends_at = excluded.trends_at, sums = excluded.sums,
    flows = excluded.flows;
  return n.answer;
end $function$;
