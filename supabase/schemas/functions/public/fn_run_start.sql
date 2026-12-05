CREATE OR REPLACE FUNCTION public.fn_run_start(p_id uuid, p_fn text, p_task text, p_shard integer, p_started timestamp with time zone)
 RETURNS void
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- after its end (the marks race): the row is whole already
  insert into private.fn_runs (id, fn, task, shard, started_at) values (p_id, left(p_fn, 60), left(p_task, 60), p_shard, p_started)
  on conflict (id) do nothing
$function$;
