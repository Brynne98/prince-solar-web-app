CREATE OR REPLACE FUNCTION plants.day_figures(p_plant bigint, p_day date)
 RETURNS plants.day_energy
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  r plants.day_energy;
  b public.plant_energy;
  h record;
  f double precision[];
  tz text := plants.tz(p_plant);
begin
  r.plant_id := p_plant; r.day := p_day; r.built_at := now();
  -- the battery sign decision the minutes below were saved under, read before them: a decision
  -- that commits while they are read leaves a stamp that differs, and the day is built again (SOLAR-737)
  r.sign_at := (select pc.batt_sign_updated_at from public.plant_config pc where pc.plant_id = p_plant);
  r.src_refill := (select max(x.closed_at) from history.days x where x.plant = p_plant and x.day = p_day and x.kind = 'minutes' and x.status <> 'queued');
  -- the brand's finished day row (synced after the day ended); else the day's 5-minute blocks
  -- (SOLAR-790: kept for good, so no longer only within the fortnight)
  select * into b from public.plant_energy pe where pe.plant_id = p_plant and pe.bucket = 'day' and pe.period = p_day and pe.pv_kwh is not null;
  r.src_synced := b.synced_at;
  r.final := plants.day_final(b.synced_at, to_timestamp(public.day_start_epoch_tz(p_day + 1, tz)));
  if r.final then
    r.pv := b.pv_kwh; r.load := b.load_kwh; r.imp := b.imp_kwh; r.exp := b.exp_kwh; r.chg := b.chg_kwh; r.dischg := b.dischg_kwh;
  else
    select s.pv::numeric / 60000.0, s.load::numeric / 60000.0, s.imp::numeric / 60000.0,
           s.exp::numeric / 60000.0, s.chg::numeric / 60000.0, s.dischg::numeric / 60000.0
      into r.pv, r.load, r.imp, r.exp, r.chg, r.dischg
      from plants.block_sums(p_plant, public.day_start_epoch_tz(p_day, tz), public.day_start_epoch_tz(p_day + 1, tz)) s;
    -- SOLAR-715: battery in and out as today had them (plants.now_build, SOLAR-789): the inverters' own
    -- day counters, each one's newest row of the day, so the day reads after midnight what it read at
    -- 23:59; the blocks' when an inverter has no counter that day
    select c.chg, c.dischg into h from plants.inverter_counters(p_plant, public.day_start_epoch_tz(p_day, tz), public.day_start_epoch_tz(p_day + 1, tz)) c;
    if h.chg is not null and r.pv is not null then r.chg := h.chg; r.dischg := h.dischg; end if;
    -- none below 0, as today's (plants.now_build); none stays none
    if r.pv < 0 then r.pv := 0; end if; if r.load < 0 then r.load := 0; end if; if r.imp < 0 then r.imp := 0; end if;
    if r.exp < 0 then r.exp := 0; end if; if r.chg < 0 then r.chg := 0; end if; if r.dischg < 0 then r.dischg := 0; end if;
  end if;
  select * into h from plants.day_has(p_plant);
  r.has_batt := h.batt; r.has_grid := h.grid;
  f := plants.day_flows_raw(p_plant, p_day);
  r.measured := f is not null;
  f := plants.day_split(f, array[r.pv, r.load, r.imp, r.exp, r.chg, r.dischg], h.batt, h.grid);
  r.pv_home := f[1]; r.pv_batt := f[2]; r.pv_grid := f[3]; r.batt_home := f[4]; r.batt_grid := f[5];
  r.grid_home := f[6]; r.grid_batt := f[7];
  r.independence := (plants.day_ratios(r.load, r.imp, null)).independence;
  return r;
end $function$;
