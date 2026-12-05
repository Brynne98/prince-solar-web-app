CREATE OR REPLACE FUNCTION public.fn_run_end(p_id uuid, p_fn text, p_task text, p_shard integer, p_started timestamp with time zone, p_status integer)
 RETURNS void
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- the whole run, whether its start landed or not
  insert into private.fn_runs as r (id, fn, task, shard, started_at, ended_at, status)
  values (p_id, left(p_fn, 60), left(p_task, 60), p_shard, p_started, now(), p_status)
  on conflict (id) do update set ended_at = now(), status = excluded.status where r.ended_at is null
$function$;
