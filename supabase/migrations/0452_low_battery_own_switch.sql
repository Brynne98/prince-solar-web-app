-- SOLAR-957: low battery works on its own. Its level per plant (plants.settings.battery_alert_pct,
-- null: off) is its on/off; the Battery switch (email and pop-up) covers only too hot and uneven
-- charging. battery_low leaves email_switch, so email_guard asks no switch for it and push_guard's
-- push_wanted(null) is true. It still lists with Battery under the bell (alert_group).

CREATE OR REPLACE FUNCTION private.email_switch(p_kind text)
 RETURNS text
 LANGUAGE sql
 IMMUTABLE
AS $function$
  select case
    when p_kind in ('grid_down', 'grid_back') then 'grid'
    -- battery_low has no switch: its level per plant is its on/off (SOLAR-957)
    when p_kind in ('batt_hot', 'batt_hot_back', 'bank_drift', 'bank_drift_back') then 'battery'
    when p_kind in ('string_dead', 'string_back') then 'panels'
    when p_kind in ('logger_stale', 'logger_back') then 'readings'
    when p_kind in ('brand_down', 'brand_back') then 'brand'
    when p_kind = 'report_week' then 'weekly'
    when p_kind = 'report_month' then 'monthly'
    when p_kind = 'report_year' then 'yearly'
    when p_kind in ('unpaid_reminder', 'unpaid_last', 'unpaid_deleted', 'free_week_soon', 'winback') then 'reminders'
  end
$function$;

CREATE OR REPLACE FUNCTION private.alert_group(p_kind text)
 RETURNS text
 LANGUAGE sql
 IMMUTABLE
AS $function$
  -- battery_low lists with Battery under the bell, though no switch silences it (SOLAR-957)
  select coalesce(private.email_switch(p_kind), case when p_kind in ('needs_relink', 'relinked', 'share_down', 'share_back') then 'brand'
                                                    when p_kind = 'battery_low' then 'battery' end)
$function$;
