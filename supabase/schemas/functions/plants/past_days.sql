CREATE OR REPLACE FUNCTION plants.past_days(p_plant bigint DEFAULT NULL::bigint, p_day date DEFAULT NULL::date, p_at timestamp with time zone DEFAULT now())
 RETURNS TABLE(plant bigint, day date, minutes boolean, ready boolean, due boolean)
 LANGUAGE sql
 STABLE
AS $function$
  -- SOLAR-747: the plants' days before today, from the first data on (or the one day p_day), and what plants.day_energy has for each. Taken into the callers' queries, as plants.block_sums is.
  --   minutes  the day has blocks with time covered (SOLAR-790)
  --   ready    its row holds the day's last uploads: the brand's finished row, or built 15 min after
  --            the day ended, with no finished row newer than its copy, and not marked to build again
  --            (sign_at -infinity, a migration's); or the day has no data
  --   due      it has no row, or an out-of-date one, and the plant's history is not being deleted
  with pl as materialized (
    select p.id, z.tz, (p_at at time zone z.tz)::date as today, h.batt, h.grid,
           exists (select 1 from private.history_delete_queue q where q.plant_id = p.id) as deleting,
           case when p_day is null then least((select min(pe.period) from public.plant_energy pe where pe.plant_id = p.id and pe.bucket = 'day'),
                 (select (to_timestamp(min(k.ts)) at time zone z.tz)::date from plants.inverter_5m k where k.plant_id = p.id and k.covered_s > 0)) end as first
      from plants.plants p cross join lateral (select plants.tz(p.id) as tz) z cross join lateral plants.day_has(p.id) h
     where p_plant is null or p.id = p_plant)
  select pl.id, c.day, m.any,
         (coalesce(d.final or d.built_at >= c.ended + interval '15 minutes', false)
          and d.sign_at is distinct from '-infinity'::timestamptz
          and not coalesce(plants.day_final(b.synced_at, c.ended) and b.synced_at is distinct from d.src_synced, false))
         or (b.period is null and not m.any),
         not pl.deleting and (d.plant_id is null or d.has_batt <> pl.batt or d.has_grid <> pl.grid
         -- yesterday's last minutes land after midnight
         or (not d.final and c.day = pl.today - 1 and d.built_at < p_at - interval '1 hour')
         -- yesterday's row built at midnight (plants.now_save) again once its last uploads are in (SOLAR-715)
         or (not d.final and c.day = pl.today - 1 and d.built_at < c.ended + interval '15 minutes' and p_at >= c.ended + interval '15 minutes')
         -- the brand's day row changed, or became finished (a nightly sync re-stamps rows it did not change)
         or (b.period is not null and (d.src_synced is null
              or (d.final and row(b.pv_kwh, b.load_kwh, b.imp_kwh, b.exp_kwh, b.chg_kwh, b.dischg_kwh) is distinct from row(d.pv, d.load, d.imp, d.exp, d.chg, d.dischg))
              or (not d.final and plants.day_final(b.synced_at, c.ended))))
         -- built under another battery sign decision, which may have turned its minutes round (SOLAR-737)
         or d.sign_at is distinct from (select pc.batt_sign_updated_at from public.plant_config pc where pc.plant_id = pl.id)
         -- its blocks built again after the row (the nightly rebuild of the last two days, a late
         -- upload; SOLAR-790), in the last 3 days. A block's time is its build's start, and a build
         -- may commit after the row was made: 2 minutes back, as plants.now_build
         or (not d.final and c.day >= pl.today - 3
             and exists (select 1 from plants.inverter_5m k where k.plant_id = pl.id and k.ts >= public.day_start_epoch_tz(c.day, pl.tz)
                           and k.ts < x.hi and k.built_at > d.built_at - interval '2 minutes'))
         or exists (select 1 from history.days h where h.plant = pl.id and h.day = c.day and h.kind = 'minutes'
                       and h.status <> 'queued' and h.closed_at > coalesce(d.src_refill, '-infinity')))
    from pl
    cross join lateral unnest(case when p_day is null then array(select pl.first + i from generate_series(0, pl.today - 1 - pl.first) i) else array[p_day] end) g(day)
    cross join lateral (select g.day, public.day_start_epoch_tz(g.day + 1, pl.tz) as hi) x
    cross join lateral (select x.day, to_timestamp(x.hi) as ended) c
    left join plants.day_energy d on d.plant_id = pl.id and d.day = c.day
    left join public.plant_energy b on b.plant_id = pl.id and b.bucket = 'day' and b.period = c.day and b.pv_kwh is not null
    cross join lateral (select exists (select 1 from plants.inverter_5m k where k.plant_id = pl.id and k.covered_s > 0
                                          and k.ts >= public.day_start_epoch_tz(c.day, pl.tz) and k.ts < x.hi) as any) m
$function$;
