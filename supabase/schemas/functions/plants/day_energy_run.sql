CREATE OR REPLACE FUNCTION plants.day_energy_run(p_limit integer DEFAULT 300)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  t record; n int := 0; t0 timestamptz := clock_timestamp();
begin
  for t in
    with pl as (select p.id as plant, (now() at time zone plants.tz(p.id))::date as today from plants.plants p),
    cand as (
      -- every day with a brand day row
      select pe.plant_id as plant, pe.period as day
        from public.plant_energy pe join pl on pl.plant = pe.plant_id
       where pe.bucket = 'day' and pe.pv_kwh is not null and pe.period < pl.today
      union
      -- the fortnight before today, which the minute rows answer for
      select pl.plant, g::date from pl cross join generate_series(pl.today - 14, pl.today - 1, interval '1 day') g
       where exists (select 1 from plants.now nw where nw.plant = pl.plant)
    )
    select c.plant, c.day
      from cand c
      join pl on pl.plant = c.plant
      left join plants.day_energy d on d.plant = c.plant and d.day = c.day
     where d.plant is null
        -- not final yet: again each hour while the minute rows answer for it
        or (not d.final and c.day >= pl.today - 15 and d.built_at < now() - interval '1 hour')
        or exists (select 1 from public.plant_energy pe where pe.plant_id = c.plant and pe.bucket = 'day' and pe.period = c.day
                      and pe.synced_at > d.built_at)
        or exists (select 1 from history.days h where h.plant = c.plant and h.day = c.day and h.kind = 'minutes'
                      and h.status <> 'queued' and h.closed_at > d.built_at)
     order by c.day desc
     limit p_limit
  loop
    insert into plants.day_energy select (plants.day_figures(t.plant, t.day)).*
    on conflict (plant, day) do update set
      pv = excluded.pv, load = excluded.load, imp = excluded.imp, exp = excluded.exp, chg = excluded.chg, dischg = excluded.dischg,
      pv_home = excluded.pv_home, pv_batt = excluded.pv_batt, pv_grid = excluded.pv_grid, batt_home = excluded.batt_home,
      batt_grid = excluded.batt_grid, grid_home = excluded.grid_home, grid_batt = excluded.grid_batt,
      measured = excluded.measured, saved = excluded.saved, independence = excluded.independence,
      final = excluded.final, built_at = excluded.built_at;
    n := n + 1;
    exit when clock_timestamp() - t0 > interval '40 seconds';
  end loop;
  return jsonb_build_object('days', n, 'ms', round(extract(epoch from clock_timestamp() - t0) * 1000));
end $function$;
