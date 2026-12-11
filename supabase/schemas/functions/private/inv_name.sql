CREATE OR REPLACE FUNCTION private.inv_name(p_plant bigint, p_sn text, p_lone boolean DEFAULT true)
 RETURNS text
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  -- An inverter as every screen, email and push names it (SOLAR-937): the owner's own name, else its
  -- place in the plant's list, in the order Equipment lists them (ord, then serial): Inverter 1, 2.
  -- p_lone false: null on a one-inverter plant, where a line never names it (string alerts).
  select case when p_lone or l.n > 1
              then coalesce(nullif(nullif(m.alias, ''), p_sn), 'Inverter ' || coalesce(l.k::text, p_sn)) end
    from (select count(*) as n, max(x.k) filter (where x.sn = p_sn) as k
            from (select i.sn, row_number() over (order by coalesce(o.ord, 9999), i.sn) as k
                    from plants.inverter_info i left join plants.meta_info o on o.sn = i.sn
                   where i.plant_id = p_plant) x) l
    left join plants.meta_info m on m.sn = p_sn
$function$;
