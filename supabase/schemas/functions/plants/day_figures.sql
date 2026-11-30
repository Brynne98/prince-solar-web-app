CREATE OR REPLACE FUNCTION plants.day_figures(p_plant bigint, p_day date)
 RETURNS plants.day_energy
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  r plants.day_energy;
  e record;
  h record;
  f double precision[];
begin
  -- as the 30 days have it: a day with no finished brand row has the minute rows' totals only
  -- within the fortnight before today, else none
  select * into e from public._plant_day_energy(p_plant, p_day, greatest(p_day, (now() at time zone plants.tz(p_plant))::date)) x
   where x.period = p_day limit 1;
  select * into h from plants.day_has(p_plant);
  f := plants.day_split(plants.day_flows_raw(p_plant, p_day),
                        array[e.pv_kwh, e.load_kwh, e.imp_kwh, e.exp_kwh, e.chg_kwh, e.dischg_kwh], h.batt, h.grid);
  r.plant_id := p_plant; r.day := p_day;
  r.pv := e.pv_kwh; r.load := e.load_kwh; r.imp := e.imp_kwh; r.exp := e.exp_kwh; r.chg := e.chg_kwh; r.dischg := e.dischg_kwh;
  r.pv_home := f[1]; r.pv_batt := f[2]; r.pv_grid := f[3]; r.batt_home := f[4]; r.batt_grid := f[5];
  r.grid_home := f[6]; r.grid_batt := f[7];
  r.measured := exists (select 1 from public.q_day_agg(p_plant, p_day, null));
  r.independence := (plants.day_ratios(e.load_kwh, e.imp_kwh, null)).independence;
  select pe.synced_at, pe.synced_at >= to_timestamp(public.day_start_epoch_tz(p_day + 1, plants.tz(p_plant)))
    into r.src_synced, r.final
    from public.plant_energy pe where pe.plant_id = p_plant and pe.bucket = 'day' and pe.period = p_day and pe.pv_kwh is not null;
  r.final := coalesce(r.final, false);
  r.src_refill := (select max(x.closed_at) from history.days x where x.plant = p_plant and x.day = p_day and x.kind = 'minutes' and x.status <> 'queued');
  r.has_batt := h.batt; r.has_grid := h.grid;
  r.built_at := now();
  return r;
end $function$;
