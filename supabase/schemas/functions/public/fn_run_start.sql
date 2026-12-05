CREATE OR REPLACE FUNCTION public.fn_run_start(p_id uuid, p_fn text, p_task text, p_shard integer)
 RETURNS void
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
  insert into private.fn_runs (id, fn, task, shard) values (p_id, left(p_fn, 60), left(p_task, 60), p_shard)
  on conflict (id) do nothing
$function$;
