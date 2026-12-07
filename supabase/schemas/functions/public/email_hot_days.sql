CREATE OR REPLACE FUNCTION public.email_hot_days(p_plant bigint)
 RETURNS integer
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- raw minutes are kept 8 days (SOLAR-790 step 4): older days count from their blocks' hottest
  -- battery reading (plants.inverter_5m.batt_c_max, SOLAR-790 plan 2)
  select count(distinct (timezone(public.plant_tz(p_plant), to_timestamp(h.ts)))::date)::int
    from (select r.ts from public.readings r
           where r.plant_id = p_plant and r.ts >= extract(epoch from now())::bigint - 30 * 86400
             and plants.batt_temp_word(r.batt_temp_c) = 'hot'
          union all
          select f.ts from plants.inverter_5m f
           where f.plant_id = p_plant and f.ts >= extract(epoch from now())::bigint - 30 * 86400
             and plants.batt_temp_word(f.batt_c_max) = 'hot') h
$function$;
