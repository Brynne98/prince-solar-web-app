CREATE OR REPLACE FUNCTION plants.day_figures(p_plant bigint, p_day date)
 RETURNS plants.day_energy
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  r plants.day_energy;
  e record;
  raw double precision[] := plants.day_flows_raw(p_plant, p_day);
  f double precision[];
  c public.plant_config;
  has_batt boolean; has_grid boolean;
begin
  select * into c from public.plant_config x where x.plant_id = p_plant;
  select * into e from public._plant_day_energy(p_plant, p_day, p_day) x limit 1;
  -- as the screens have them: a battery unless set to none; a grid unless off-grid
  has_batt := c.has_battery is distinct from false;
  has_grid := coalesce((select n.answer->'grid'->>'kind' from plants.now n where n.plant = p_plant), '') <> 'off_grid';
  f := plants.day_split(raw, array[e.pv_kwh, e.load_kwh, e.imp_kwh, e.exp_kwh, e.chg_kwh, e.dischg_kwh], has_batt, has_grid);
  r.plant := p_plant; r.day := p_day;
  r.pv := e.pv_kwh; r.load := e.load_kwh; r.imp := e.imp_kwh; r.exp := e.exp_kwh; r.chg := e.chg_kwh; r.dischg := e.dischg_kwh;
  r.pv_home := f[1]; r.pv_batt := f[2]; r.pv_grid := f[3]; r.batt_home := f[4]; r.batt_grid := f[5];
  r.grid_home := f[6]; r.grid_batt := f[7];
  r.measured := exists (select 1 from public.q_day_agg(p_plant, p_day, null));
  select x.saved, x.independence into r.saved, r.independence from plants.day_ratios(e.load_kwh, e.imp_kwh, c.tariff_import) x;
  r.final := exists (select 1 from public.plant_energy pe where pe.plant_id = p_plant and pe.bucket = 'day' and pe.period = p_day
                        and pe.pv_kwh is not null and pe.synced_at >= to_timestamp(public.day_start_epoch_tz(p_day + 1, plants.tz(p_plant))));
  r.built_at := now();
  return r;
end $function$;
