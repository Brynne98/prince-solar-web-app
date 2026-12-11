CREATE OR REPLACE FUNCTION private.inv_name(p_plant bigint, p_sn text, p_lone boolean DEFAULT true)
 RETURNS text
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  -- One inverter's name from private.inv_list (SOLAR-937); one no longer on the plant: its own name,
  -- else its serial. p_lone false: null on a one-inverter plant, where a line never names it (string alerts);
  -- one no longer listed counts the plant as it is now.
  select case when p_lone or coalesce(l.n, (select count(*) from plants.inverter_info i where i.plant_id = p_plant)) > 1
              then coalesce(l.name, nullif(nullif(m.alias, ''), p_sn), 'Inverter ' || p_sn) end
    from (select 1) one
    left join private.inv_list(p_plant) l on l.sn = p_sn
    left join plants.meta_info m on m.sn = p_sn
$function$;
