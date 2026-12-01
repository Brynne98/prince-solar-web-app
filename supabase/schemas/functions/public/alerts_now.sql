CREATE OR REPLACE FUNCTION public.alerts_now(p_ts bigint, p_plants bigint[])
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  m bigint;
  r jsonb;
  failed jsonb := '[]'::jsonb;
begin
  for m in
    select distinct a.ts from public.agg_minute a join private.plant_alert_state s on s.plant_id = a.plant_id
     where a.plant_id = any (p_plants) and a.ts >= p_ts - 600 and a.ts < p_ts and a.ts > coalesce(s.stepped_ts, 0)
     order by 1
  loop
    r := public.email_poll_step(m, '[]'::jsonb, p_plants);
    failed := failed || coalesce(r->'failed', '[]'::jsonb);
  end loop;
  r := public.email_poll_step(p_ts, '[]'::jsonb, p_plants);
  return jsonb_build_object('plants', r->'plants', 'failed', failed || coalesce(r->'failed', '[]'::jsonb));
end $function$;
