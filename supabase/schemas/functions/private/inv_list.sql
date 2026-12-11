CREATE OR REPLACE FUNCTION private.inv_list(p_plant bigint)
 RETURNS TABLE(sn text, name text, k bigint, n bigint)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  -- The plant's inverters as Equipment lists and names them (SOLAR-937), the one rule alerts and the
  -- app use: by parallel role, main first, when every one has a role the app names (model M1, S2-S4,
  -- SOLAR-938), else the brand's order (ord, then serial). name: the owner's own, else "Inverter k".
  with x as (
    select i.sn, o.alias, o.ord, o.model,
           bool_and(coalesce(o.model ~ '^(M1|S[2-4])$', false)) over () as roles
      from plants.inverter_info i left join plants.meta_info o on o.sn = i.sn
     where i.plant_id = p_plant
  ), y as (
    select x.*, row_number() over (order by case when x.roles then substr(x.model, 2, 1)::int end, coalesce(x.ord, 9999), x.sn) as k,
           count(*) over () as n
      from x
  )
  select y.sn, coalesce(nullif(nullif(y.alias, ''), y.sn), 'Inverter ' || y.k), y.k, y.n from y
$function$;
