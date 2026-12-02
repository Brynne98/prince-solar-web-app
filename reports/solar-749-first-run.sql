-- read only: what the first run would take (plant, settings row, log rows, inverters)
select f.plant, (select count(*) from public.plant_config x where x.plant_id = f.plant) as config,
       (select count(*) from public.config_changes x where x.plant_id = f.plant) as log,
       (select count(*) from private.inverters x where x.plant_id = f.plant) as inverters
  from billing.plant_facts f
 where f.history_purged_at is not null
   and not exists (select 1 from plants.login_plants lp join plants.logins l on l.id = lp.login where lp.plant = f.plant and l.kind = 'login')
   and not exists (select 1 from plants.claims c where c.plant = f.plant)
   and not exists (select 1 from billing.seats s where s.plant = f.plant and s.closed_at is null)
   and (exists (select 1 from public.plant_config x where x.plant_id = f.plant) or exists (select 1 from public.config_changes x where x.plant_id = f.plant)
     or exists (select 1 from private.meta x where x.plant_id = f.plant) or exists (select 1 from private.inverters x where x.plant_id = f.plant)
     or exists (select 1 from plants.now x where x.plant = f.plant) or exists (select 1 from plants.login_plants x where x.plant = f.plant)
     or exists (select 1 from history.imports x where x.plant = f.plant) or exists (select 1 from history.totals x where x.plant = f.plant))
 order by 1;
