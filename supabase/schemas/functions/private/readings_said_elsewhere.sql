CREATE OR REPLACE FUNCTION private.readings_said_elsewhere(p_plant bigint)
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  -- A6 (SOLAR-682): "readings stopped" is not sent while the plant's stored reason (SOLAR-705 R3)
  -- is one with its own message (plant gone, login refused, reconnected, brand down) or ours to fix
  select exists (select 1 from plants.now n where n.plant = p_plant
                  and n.answer->>'reason' in ('plant_gone', 'login_refused', 'reconnected', 'brand_down', 'our_side'))
      -- SOLAR-902: nor for 60 min (plants.quiet's window) after a login on the plant came back.
      -- "reconnected" ends at the first reading, but a slave inverter uploads every 5 min, so its
      -- gap from the refused time would still read as quiet. A gap that starts after the reconnect
      -- can't reach 60 min inside this window. While refused, email_sweep checks only plants a
      -- login that answers now reads.
      or exists (select 1 from plants.logins_back(now() - interval '60 minutes') l
                   join plants.list_info lp on lp.login = l.login
                  where lp.plant = p_plant and lp.gone_at is null)
$function$;
