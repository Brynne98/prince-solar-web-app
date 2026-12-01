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
  -- the battery sign decision the minutes below were saved under, read before them: a decision
  -- that commits while they are read leaves a stamp that differs, and the day is built again (SOLAR-737)
  r.sign_at := (select pc.batt_sign_updated_at from public.plant_config pc where pc.plant_id = p_plant);
  -- the brand's finished day row (synced after the day ended); else, within the fortnight before
  -- today, the minute rows' totals; else none
  select pe.pv_kwh, pe.load_kwh, pe.imp_kwh, pe.exp_kwh, pe.chg_kwh, pe.dischg_kwh into e
    from public.plant_energy pe
   where pe.plant_id = p_plant and pe.bucket = 'day' and pe.period = p_day and pe.pv_kwh is not null
     and pe.synced_at >= to_timestamp(public.day_start_epoch_tz(p_day + 1, plants.tz(p_plant)));
  if not found and p_day >= (now() at time zone plants.tz(p_plant))::date - 14 then
    select (sum(m.pv_w) / 60000.0)::double precision as pv_kwh, (sum(m.load_w) / 60000.0)::double precision as load_kwh,
           (sum(greatest(m.grid_w, 0)) / 60000.0)::double precision as imp_kwh, (sum(greatest(-m.grid_w, 0)) / 60000.0)::double precision as exp_kwh,
           (sum(greatest(m.batt_w, 0)) / 60000.0)::double precision as chg_kwh, (sum(greatest(-m.batt_w, 0)) / 60000.0)::double precision as dischg_kwh
      into e
      from public.agg_minute m
     where m.plant_id = p_plant and m.ts >= public.day_start_epoch_tz(p_day, plants.tz(p_plant))
       and m.ts < public.day_start_epoch_tz(p_day + 1, plants.tz(p_plant));
  end if;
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
