-- ============================================================================
-- 0318 — a battery sign decision sums today and the day rows again (SOLAR-737).
--
-- public.batt_sign_detect turns a plant's stored battery watts round when the vote disagrees
-- with the sign the poller assumed. plants.now keeps today's sums and only adds newer minutes,
-- so today's charge and discharge kept the old sign until midnight, and plants.day_energy rows
-- (the fortnight's days are summed from the minutes) kept it for good.
-- Now the decision rebuilds plants.now in full when it turned any minute, and
-- plants.day_energy_run builds again every day row built before the plant's last sign decision.
-- Grants unchanged (create or replace keeps them).
-- ============================================================================

CREATE OR REPLACE FUNCTION public.batt_sign_detect(p_plant bigint, p_default text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
declare
  cur      record;
  votes_c  int;
  votes_d  int;
  detected text;
  used     text;
  since    bigint;
  n_read   int := 0;
  n_agg    int := 0;
begin
  -- the nightly rollup is working: decide on a later poll (SOLAR-651). First, before
  -- the vote reads readings, so this never waits for the key holding a table lock.
  if not pg_try_advisory_xact_lock_shared(8, 651) then
    return jsonb_build_object('plant', p_plant, 'skipped', 'rollup busy');
  end if;
  select batt_positive_means, batt_sign_source, batt_sign_updated_at into cur
    from public.plant_config where plant_id = p_plant;
  if cur.batt_sign_source = 'user' then
    return jsonb_build_object('plant', p_plant, 'skipped', 'user override');
  end if;

  -- Half an hour apart, same inverter, real (not carried) rows, battery working
  -- hard enough that SoC must move a whole percent, and power keeping one sign
  -- for the whole window. (A 26 kWh pack at 900 W moves ~0.6 %/10 min, which an
  -- integer SoC cannot show; 30 min is the shortest window that always can.)
  with r as (
    select sn, ts, batt_soc, batt_power_w,
           lag(batt_soc, 30) over w as soc0,
           lag(ts, 30)       over w as ts0,
           min(sign(batt_power_w)) over (partition by sn order by ts rows between 30 preceding and current row) as smin,
           max(sign(batt_power_w)) over (partition by sn order by ts rows between 30 preceding and current row) as smax
      from public.readings
     where plant_id = p_plant
       and ts > extract(epoch from now())::bigint - 86400
       and not carried
       and batt_soc between 1 and 100
       and batt_power_w is not null
    window w as (partition by sn order by ts)
  ),
  v as (
    select case when batt_power_w > 0 and batt_soc > soc0 then 'charging'
                when batt_power_w < 0 and batt_soc < soc0 then 'charging'
                when batt_power_w > 0 and batt_soc < soc0 then 'discharging'
                when batt_power_w < 0 and batt_soc > soc0 then 'discharging' end as vote
      from r
     where ts0 is not null and ts - ts0 between 1700 and 2100
       and abs(batt_power_w) >= 200 and smin = smax
       and abs(batt_soc - soc0) >= 1
  )
  select count(*) filter (where vote = 'charging'), count(*) filter (where vote = 'discharging')
    into votes_c, votes_d from v where vote is not null;

  if votes_c + votes_d < 6 then
    return jsonb_build_object('plant', p_plant, 'votes', jsonb_build_object('charging', votes_c, 'discharging', votes_d), 'decided', false);
  end if;
  if votes_c >= 9 * votes_d then detected := 'charging';
  elsif votes_d >= 9 * votes_c then detected := 'discharging';
  else
    return jsonb_build_object('plant', p_plant, 'votes', jsonb_build_object('charging', votes_c, 'discharging', votes_d), 'decided', false, 'reason', 'split');
  end if;

  -- What the poller has been assuming for rows since the last decision.
  used := coalesce(cur.batt_positive_means, p_default);
  since := coalesce(extract(epoch from cur.batt_sign_updated_at)::bigint, 0);

  if detected is distinct from used then
    update public.readings set batt_w = -batt_w
     where plant_id = p_plant and ts >= since and batt_w is not null;
    get diagnostics n_read = row_count;
    -- raw days the rollup already started hold 5-minute rows of the old sign: redo this plant
    update private.rollup_progress
       set redo = array(select distinct unnest(redo || p_plant))
     where parent = 'readings' and next_ts > lo and since < hi;
    update public.agg_minute set batt_w = -batt_w
     where plant_id = p_plant and ts >= since and source in ('poller', 'poller_partial') and batt_w is not null;
    get diagnostics n_agg = row_count;
  end if;

  update public.plant_config
     set batt_positive_means = detected, batt_sign_source = 'detected', batt_sign_updated_at = now()
   where plant_id = p_plant;
  -- SOLAR-737: today's kept sums only grow forward, so the turned minutes sum today again now;
  -- the day rows built before this decision are built again by plants.day_energy_run
  if n_agg > 0 then
    perform plants.now_save(p_plant, clock_timestamp(), true);
  end if;

  return jsonb_build_object('plant', p_plant, 'detected', detected, 'was', used,
                            'votes', jsonb_build_object('charging', votes_c, 'discharging', votes_d),
                            'flipped', jsonb_build_object('readings', n_read, 'agg', n_agg), 'decided', true);
end $function$;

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
        -- yesterday's last minutes land after midnight; a day leaving the fortnight loses its minute totals
        or (not d.final and c.day in (pl.today - 1, pl.today - 15) and d.built_at < now() - interval '1 hour')
        -- yesterday's row built at midnight (plants.now_save) again once its last uploads are in (SOLAR-715)
        or (not d.final and c.day = pl.today - 1
            and d.built_at < to_timestamp(public.day_start_epoch_tz(pl.today, plants.tz(c.plant))) + interval '15 minutes'
            and now() >= to_timestamp(public.day_start_epoch_tz(pl.today, plants.tz(c.plant))) + interval '15 minutes')
        -- the brand's day row changed, or became finished (a nightly sync re-stamps rows it did not change)
        or exists (select 1 from public.plant_energy pe where pe.plant_id = c.plant and pe.bucket = 'day' and pe.period = c.day
                      and pe.pv_kwh is not null
                      and (d.src_synced is null
                           or (row(pe.pv_kwh, pe.load_kwh, pe.imp_kwh, pe.exp_kwh, pe.chg_kwh, pe.dischg_kwh) is distinct from
                               row(d.pv, d.load, d.imp, d.exp, d.chg, d.dischg) and d.final)
                           or (not d.final and pe.synced_at >= to_timestamp(public.day_start_epoch_tz(c.day + 1, plants.tz(c.plant))))))
        -- built before the plant's battery sign was decided, which may have turned its minutes round (SOLAR-737)
        or d.built_at < (select pc.batt_sign_updated_at from public.plant_config pc where pc.plant_id = c.plant)
        or exists (select 1 from history.days h where h.plant = c.plant and h.day = c.day and h.kind = 'minutes'
                      and h.status <> 'queued' and h.closed_at > coalesce(d.src_refill, '-infinity'))
     order by c.day desc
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
      has_grid = excluded.has_grid, built_at = excluded.built_at;
    n := n + 1;
    exit when clock_timestamp() - t0 > interval '40 seconds';
  end loop;
  return jsonb_build_object('days', n, 'ms', round(extract(epoch from clock_timestamp() - t0) * 1000));
end $function$;
