CREATE OR REPLACE FUNCTION public.day_flows(p_plant bigint, p_day date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  id bigint := public.my_plant(p_plant);
  f double precision[];
begin
  -- SOLAR-794: a past day with no day row (before the plant's history): its seven flows from its
  -- 5-minute readings, the one rule (plants.day_flows_raw; was the app's dayFlows). Only for the
  -- caller's own plants (public.my_plant); null for today or a day with no readings. plpgsql, so
  -- the day is read once
  if id is null or p_day >= (now() at time zone plants.tz(id))::date then return null; end if;
  f := plants.day_flows_raw(id, p_day);
  if f is null then return null; end if;
  return jsonb_build_object('pvHome', round(f[1]::numeric, 4), 'pvBatt', round(f[2]::numeric, 4), 'pvGrid', round(f[3]::numeric, 4),
           'battHome', round(f[4]::numeric, 4), 'battGrid', round(f[5]::numeric, 4),
           'gridHome', round(f[6]::numeric, 4), 'gridBatt', round(f[7]::numeric, 4));
end $function$;
