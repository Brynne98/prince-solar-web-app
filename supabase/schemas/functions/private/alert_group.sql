CREATE OR REPLACE FUNCTION private.alert_group(p_kind text)
 RETURNS text
 LANGUAGE sql
 IMMUTABLE
AS $function$
  -- battery_low lists with Battery under the bell, though no switch silences it (SOLAR-957)
  select coalesce(private.email_switch(p_kind), case when p_kind in ('needs_relink', 'relinked', 'share_down', 'share_back') then 'brand'
                                                    when p_kind = 'battery_low' then 'battery' end)
$function$;
