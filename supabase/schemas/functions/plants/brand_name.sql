CREATE OR REPLACE FUNCTION plants.brand_name(p_plant bigint, p_login text DEFAULT NULL::text, p_user uuid DEFAULT NULL::uuid)
 RETURNS text
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- SOLAR-731: the name an owner reads for a brand: the plant's; with no plant, the login's (an alert's
  -- data.account); else the user's logins' when they are all one brand; else the default brand's
  select coalesce((select b.display_name from plants.brands b where b.code = plants.brand_of(p_plant)),
                  (select b.display_name from plants.logins l join plants.brands b on b.code = l.brand
                    where l.id::text = p_login),
                  (select min(b.display_name) from plants.logins l join plants.brands b on b.code = l.brand
                    where l.user_id = p_user and l.kind = 'login' having count(distinct l.brand) = 1),
                  (select b.display_name from plants.brands b where b.is_default order by b.code limit 1))
$function$;
