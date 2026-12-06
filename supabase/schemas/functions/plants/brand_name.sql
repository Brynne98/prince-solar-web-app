CREATE OR REPLACE FUNCTION plants.brand_name(p_plant bigint)
 RETURNS text
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- SOLAR-731: the name an owner reads for a plant's brand; with no plant, the default brand's
  select coalesce((select b.display_name from plants.brands b where b.code = plants.brand_of(p_plant)),
                  (select b.display_name from plants.brands b where b.is_default order by b.code limit 1))
$function$;
