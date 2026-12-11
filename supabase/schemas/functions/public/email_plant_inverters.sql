CREATE OR REPLACE FUNCTION public.email_plant_inverters(p_plant bigint)
 RETURNS TABLE(sn text, name text, last_dev bigint)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- in Equipment's order, each by its name there (SOLAR-937)
  select l.sn, l.name, s.last_dev
    from private.inv_list(p_plant) l
    left join private.inverter_alert_state s on s.plant_id = p_plant and s.sn = l.sn
   order by l.k
$function$;
