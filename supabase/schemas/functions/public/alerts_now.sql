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
    -- the minutes read in the 10 before (raw readings: one per plant per minute read, SOLAR-790 plan 3)
    select distinct r.ts from public.readings r join private.plant_alert_state s on s.plant_id = r.plant_id
     where r.plant_id = any (p_plants) and r.ts >= p_ts - 600 and r.ts < p_ts and r.ts > coalesce(s.stepped_ts, 0)
     order by 1
  loop
    r := public.email_poll_step(m, '[]'::jsonb, p_plants);
    failed := failed || coalesce(r->'failed', '[]'::jsonb);
  end loop;
  r := public.email_poll_step(p_ts, '[]'::jsonb, p_plants);
  return jsonb_build_object('plants', r->'plants', 'failed', failed || coalesce(r->'failed', '[]'::jsonb));
end $function$;
