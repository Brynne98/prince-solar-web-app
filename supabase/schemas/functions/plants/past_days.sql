CREATE OR REPLACE FUNCTION plants.past_days(p_plant bigint DEFAULT NULL::bigint, p_day date DEFAULT NULL::date, p_at timestamp with time zone DEFAULT now())
 RETURNS TABLE(plant bigint, day date, minutes boolean, ready boolean, due boolean)
 LANGUAGE sql
 STABLE
AS $function$
  -- SOLAR-747: the plants' days before today, from the first data on (p_plant, p_day: one of them),
  -- and what plants.day_energy has for each. Taken into the callers' queries, as plants.minute_sums is.
  --   minutes  the day has minute rows
  --   ready    its row holds the day's last uploads: the brand's finished row, or built 15 min after
  --            the day ended, with no finished row newer than its copy; or the day has no data
  --   due      it has no row, or an out-of-date one
  -- A plant whose history is being deleted has none.
  with pl as materialized (
    select p.id, z.tz, (p_at at time zone z.tz)::date as today, h.batt, h.grid,
           least((select min(pe.period) from public.plant_energy pe where pe.plant_id = p.id and pe.bucket = 'day'),
                 (select (to_timestamp(min(f.ts)) at time zone z.tz)::date from public.agg_5m f where f.plant_id = p.id),
                 (select (to_timestamp(min(a.ts)) at time zone z.tz)::date from public.agg_minute a where a.plant_id = p.id)) as first
      from plants.plants p cross join lateral (select plants.tz(p.id) as tz) z cross join lateral plants.day_has(p.id) h
     where (p_plant is null or p.id = p_plant) and not exists (select 1 from private.history_delete_queue q where q.plant_id = p.id))
  select pl.id, c.day, m.any,
         (coalesce(d.final or d.built_at >= c.ended + interval '15 minutes', false)
          and not coalesce(plants.day_final(b.synced_at, c.ended) and b.synced_at is distinct from d.src_synced, false))
         or (b.period is null and not m.any),
         d.plant_id is null or d.has_batt <> pl.batt or d.has_grid <> pl.grid
         -- yesterday's last minutes land after midnight; a day leaving the fortnight loses its minute totals
         or (not d.final and c.day in (pl.today - 1, pl.today - 15) and d.built_at < p_at - interval '1 hour')
         -- yesterday's row built at midnight (plants.now_save) again once its last uploads are in (SOLAR-715)
         or (not d.final and c.day = pl.today - 1 and d.built_at < c.ended + interval '15 minutes' and p_at >= c.ended + interval '15 minutes')
         -- the brand's day row changed, or became finished (a nightly sync re-stamps rows it did not change)
         or (b.period is not null and (d.src_synced is null
              or (d.final and row(b.pv_kwh, b.load_kwh, b.imp_kwh, b.exp_kwh, b.chg_kwh, b.dischg_kwh) is distinct from row(d.pv, d.load, d.imp, d.exp, d.chg, d.dischg))
              or (not d.final and plants.day_final(b.synced_at, c.ended))))
         -- built under another battery sign decision, which may have turned its minutes round (SOLAR-737)
         or d.sign_at is distinct from (select pc.batt_sign_updated_at from public.plant_config pc where pc.plant_id = pl.id)
         or exists (select 1 from history.days h where h.plant = pl.id and h.day = c.day and h.kind = 'minutes'
                       and h.status <> 'queued' and h.closed_at > coalesce(d.src_refill, '-infinity'))
    from pl
    cross join lateral generate_series(greatest(pl.first, p_day), least(pl.today - 1, p_day), interval '1 day') g
    cross join lateral (select g::date as day, public.day_start_epoch_tz(g::date + 1, pl.tz) as hi) x
    cross join lateral (select x.day, to_timestamp(x.hi) as ended) c
    left join plants.day_energy d on d.plant_id = pl.id and d.day = c.day
    left join public.plant_energy b on b.plant_id = pl.id and b.bucket = 'day' and b.period = c.day and b.pv_kwh is not null
    cross join lateral (select exists (select 1 from public.agg_minute a where a.plant_id = pl.id
                                          and a.ts >= public.day_start_epoch_tz(c.day, pl.tz) and a.ts < x.hi) as any) m
   where pl.first is not null
$function$;
