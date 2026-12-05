CREATE OR REPLACE FUNCTION public.fn_run_start(p_fn text, p_task text, p_shard integer)
 RETURNS bigint
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
  insert into private.fn_runs (fn, task, shard) values (left(p_fn, 60), left(p_task, 60), p_shard) returning id
$function$;
