CREATE OR REPLACE FUNCTION private.error_blip_repeats(p_fn text, p_kind text, p_in_run boolean, p_from timestamp with time zone, p_to timestamp with time zone)
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  select case
    when p_in_run then
      exists (select 1
                from (select y.started_at, count(*) over w runs, count(*) filter (where y.blip) over w blips
                        from (select r.id, r.task, r.shard, r.started_at,
                                     exists (select 1 from private.error_notes e
                                              where e.fn = p_fn and e.kind = p_kind and e.blip and e.in_run
                                                and e.at >= r.started_at and e.at <= r.ended_at + interval '30 seconds') blip
                                from private.fn_runs r
                               where r.fn = p_fn and r.ended_at is not null
                                 and r.started_at > p_from - interval '1 day' and r.started_at <= p_to) y
                      window w as (partition by y.task, y.shard order by y.started_at, y.id rows between 2 preceding and current row)) x
               where x.started_at > p_from and x.runs = 3 and x.blips = 3)
    else
      exists (select 1
                from private.error_notes a
               where a.fn = p_fn and a.kind = p_kind and a.blip and not a.in_run and a.at > p_from and a.at <= p_to
                 and (select count(distinct date_trunc('minute', b.at)) from private.error_notes b
                       where b.fn = p_fn and b.kind = p_kind and b.blip and not b.in_run
                         and b.at >= a.at and b.at < a.at + interval '10 minutes' and b.at <= p_to) >= 3)
  end
$function$;
