-- SOLAR-749, read only, after 0326 and before LET_GO_ON is set to 1: what the first run would delete.
-- plants.unkept() is the list the run itself uses. share_row: the share login's row, with the time it went
-- missing (a share that ended before the log began, 23 Nov, shows here and nowhere else).
select p.id, p.vendor_id, p.created_at::date as made, f.history_purged_at::date as readings_deleted,
       (select string_agg(lp.plant_name || coalesce(' (gone ' || lp.gone_at::date || ')', ''), ', ') from plants.login_plants lp where lp.plant = p.id) as share_row,
       (select count(*) from public.plant_config x where x.plant_id = p.id) as config,
       (select count(*) from public.config_changes x where x.plant_id = p.id) as log,
       (select count(*) from private.inverters x where x.plant_id = p.id) as inverters
  from plants.unkept() u join plants.plants p on p.id = u join billing.plant_facts f on f.plant = u
 order by 1;
