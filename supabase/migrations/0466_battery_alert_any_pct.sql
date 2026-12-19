-- SOLAR-1057: the low battery warning takes the owner's own percent from Plant settings, any
-- whole number 1 to 99. Was 10 to 90 in steps of 5 (0436, the old picker). Every stored value
-- passes the new rule, so nothing moves.
alter table public.plant_config drop constraint plant_config_battery_alert_pct_ok;
alter table public.plant_config add constraint plant_config_battery_alert_pct_ok
  check (battery_alert_pct between 1 and 99);
