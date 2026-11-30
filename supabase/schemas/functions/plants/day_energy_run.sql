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
    with pl as (
      select p.id as plant, (now() at time zone plants.tz(p.id))::date as today, h.batt, h.grid,
             least((select min(pe.period) from public.plant_energy pe where pe.plant_id = p.id and pe.bucket = 'day'),
                   (select (to_timestamp(min(f.ts)) at time zone plants.tz(p.id))::date from public.agg_5m f where f.plant_id = p.id),
                   (select (to_timestamp(min(a.ts)) at time zone plants.tz(p.id))::date from public.agg_minute a where a.plant_id = p.id)) as first
        from plants.plants p cross join lateral plants.day_has(p.id) h
       where not exists (select 1 from private.history_delete_queue q where q.plant_id = p.id)),
    cand as (select pl.plant, g::date as day from pl cross join generate_series(pl.first, pl.today - 1, interval '1 day') g where pl.first is not null)
    select c.plant, c.day
      from cand c
      join pl on pl.plant = c.plant
      left join plants.day_energy d on d.plant_id = c.plant and d.day = c.day
     where d.plant_id is null
        or d.has_batt <> pl.batt or d.has_grid <> pl.grid
        or (not d.final and c.day >= pl.today - 15 and d.built_at < now() - interval '1 hour')
        or exists (select 1 from public.plant_energy pe where pe.plant_id = c.plant and pe.bucket = 'day' and pe.period = c.day
                      and pe.synced_at is distinct from d.src_synced)
        or exists (select 1 from history.days h where h.plant = c.plant and h.day = c.day and h.kind = 'minutes'
                      and h.status <> 'queued' and h.closed_at > coalesce(d.src_refill, '-infinity'))
     order by c.day desc
     limit p_limit
  loop
    insert into plants.day_energy select r.* from plants.day_figures(t.plant, t.day) r
    on conflict (plant_id, day) do update set
      pv = excluded.pv, load = excluded.load, imp = excluded.imp, exp = excluded.exp, chg = excluded.chg, dischg = excluded.dischg,
      pv_home = excluded.pv_home, pv_batt = excluded.pv_batt, pv_grid = excluded.pv_grid, batt_home = excluded.batt_home,
      batt_grid = excluded.batt_grid, grid_home = excluded.grid_home, grid_batt = excluded.grid_batt,
      measured = excluded.measured, independence = excluded.independence, final = excluded.final,
      src_synced = excluded.src_synced, src_refill = excluded.src_refill, has_batt = excluded.has_batt,
      has_grid = excluded.has_grid, built_at = excluded.built_at;
    n := n + 1;
    exit when clock_timestamp() - t0 > interval '40 seconds';
  end loop;
  return jsonb_build_object('days', n, 'ms', round(extract(epoch from clock_timestamp() - t0) * 1000));
end $function$;
