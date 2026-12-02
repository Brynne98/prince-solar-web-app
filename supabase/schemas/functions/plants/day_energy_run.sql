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
    select x.plant, x.day from plants.past_days() x where x.due
     order by x.day desc
     limit p_limit
  loop
    -- the plant's day-row lock: plants.now_save only tries it, so neither waits on the other in a cycle
    perform pg_advisory_xact_lock(hashtext('plants.day_energy'), hashtext(t.plant::text));
    insert into plants.day_energy select r.* from plants.day_figures(t.plant, t.day) r
    on conflict (plant_id, day) do update set
      pv = excluded.pv, load = excluded.load, imp = excluded.imp, exp = excluded.exp, chg = excluded.chg, dischg = excluded.dischg,
      pv_home = excluded.pv_home, pv_batt = excluded.pv_batt, pv_grid = excluded.pv_grid, batt_home = excluded.batt_home,
      batt_grid = excluded.batt_grid, grid_home = excluded.grid_home, grid_batt = excluded.grid_batt,
      measured = excluded.measured, independence = excluded.independence, final = excluded.final,
      src_synced = excluded.src_synced, src_refill = excluded.src_refill, has_batt = excluded.has_batt,
      has_grid = excluded.has_grid, built_at = excluded.built_at, sign_at = excluded.sign_at;
    n := n + 1;
    exit when clock_timestamp() - t0 > interval '40 seconds';
  end loop;
  return jsonb_build_object('days', n, 'ms', round(extract(epoch from clock_timestamp() - t0) * 1000));
end $function$;
