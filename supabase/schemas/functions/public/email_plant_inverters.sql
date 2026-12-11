CREATE OR REPLACE FUNCTION public.email_plant_inverters(p_plant bigint)
 RETURNS TABLE(sn text, name text, last_dev bigint)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- in Equipment's order, each by its name there (SOLAR-937)
  select i.sn, private.inv_name(p_plant, i.sn), s.last_dev
    from plants.inverter_info i
    left join plants.meta_info m on m.sn = i.sn
    left join private.inverter_alert_state s on s.plant_id = i.plant_id and s.sn = i.sn
   where i.plant_id = p_plant
   order by coalesce(m.ord, 9999), i.sn
$function$;
