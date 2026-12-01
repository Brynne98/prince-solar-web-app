CREATE OR REPLACE FUNCTION public.login_outcomes(p_outcomes jsonb)
 RETURNS void
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
  update plants.logins a set last_try_at = now(), last_try = o.outcome,
         -- SOLAR-727: brand-fault tries in a row; a good one ends the run, ours leaves it
         vendor_n = case o.outcome when 'vendor' then a.vendor_n + 1 when 'ok' then 0 else a.vendor_n end
    from jsonb_to_recordset(coalesce(p_outcomes, '[]'::jsonb)) as o(account uuid, outcome text)
   where a.id = o.account and o.outcome in ('ok', 'vendor', 'ours')
$function$;
