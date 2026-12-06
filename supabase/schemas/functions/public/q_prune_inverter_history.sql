CREATE OR REPLACE FUNCTION public.q_prune_inverter_history(p_plant bigint, p_days integer DEFAULT 8)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  cutoff bigint := ((extract(epoch from now())::bigint - p_days * 86400) / 300) * 300;
  n integer;
begin
  perform private.history_fence();                                         -- 0277
  if private.history_deleting(p_plant) then return 0; end if;
  insert into public.inverter_history_5m
    (plant_id, sn, ts, n, ac_max, dc_max, dc_min, vac_min, vac_max, vac_last, fac_min, fac_max, gfac_min, gfac_max)
  select plant_id, sn, (ts / 300) * 300, count(*),
         max(ac_c), max(dc_c), min(dc_c), min(vac_v), max(vac_v),
         (array_agg(vac_v order by ts desc) filter (where vac_v is not null))[1],
         min(fac_hz), max(fac_hz), min(grid_fac_hz), max(grid_fac_hz)
    from public.inverter_history
   where plant_id = p_plant and ts < cutoff
   group by plant_id, sn, (ts / 300) * 300
  -- a slot rolled up before, from a partial fetch: a retry with more minutes replaces it (SOLAR-790 step 4)
  on conflict (plant_id, sn, ts) do update
    set n = excluded.n, ac_max = excluded.ac_max, dc_max = excluded.dc_max, dc_min = excluded.dc_min,
        vac_min = excluded.vac_min, vac_max = excluded.vac_max, vac_last = excluded.vac_last,
        fac_min = excluded.fac_min, fac_max = excluded.fac_max, gfac_min = excluded.gfac_min, gfac_max = excluded.gfac_max
    where public.inverter_history_5m.n < excluded.n;

  with del as (
    delete from public.inverter_history
     where plant_id = p_plant and ts < cutoff
    returning 1)
  select count(*) into n from del;
  return n;
end $function$;
