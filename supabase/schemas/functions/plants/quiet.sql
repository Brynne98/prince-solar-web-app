CREATE OR REPLACE FUNCTION plants.quiet(p_since bigint, p_at bigint, p_rhythm integer DEFAULT 0)
 RETURNS text
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO ''
AS $function$
  -- SOLAR-806: the one rule for a plant or an inverter with no new reading since p_since (the poll
  -- minute its newest upload first reached us), at p_at: from 60 min 'offline' (the header's word
  -- and the "No readings" alert), from 15 min 'delayed' (a slow logger: its own pace plus 3 min),
  -- else null; null with no time to judge (now_build passes 0 for an inverter not seen: offline)
  select case when p_at - p_since >= 3600 then 'offline'
              when p_at - p_since >= greatest(900, p_rhythm + 180) then 'delayed' end
$function$;
