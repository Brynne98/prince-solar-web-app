CREATE OR REPLACE FUNCTION private.agg_minute_rollup(p_days integer DEFAULT 61)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  cutoff bigint := ((extract(epoch from now())::bigint - p_days * 86400) / 300) * 300;
  made bigint; gone bigint;
begin
  if not private.jobs_on() then return jsonb_build_object('off', true); end if;   -- a restored copy keeps its minutes (0339)
  perform private.history_fence();                                         -- 0277
  insert into public.agg_5m
    (plant_id, ts, n, n_poller, n_refill, refill_read,
     pv_w_avg, pv_w_min, pv_w_max, load_w_avg, load_w_min, load_w_max,
     batt_w_avg, batt_w_min, batt_w_max, grid_w_avg, grid_w_min, grid_w_max,
     soc_avg, soc_min, soc_max, grid_in_w_avg, grid_out_w_avg, batt_pos_w_avg, batt_neg_w_avg)
  select g.plant_id, g.b, g.n, g.n_poller,
         -- the minute readings already rolled up (this job missed its day): which inverter read a
         -- refilled minute is not known, so neither is kept and slice_coverage guesses, as before.
         -- No refill minute: nothing to know
         case when g.n_refill = 0 or r5.b is null then g.n_refill end,
         case when g.n_refill = 0 or r5.b is null then coalesce(o.m, '{}'::jsonb) end,
         g.pv_w_avg, g.pv_w_min, g.pv_w_max, g.load_w_avg, g.load_w_min, g.load_w_max,
         g.batt_w_avg, g.batt_w_min, g.batt_w_max, g.grid_w_avg, g.grid_w_min, g.grid_w_max,
         g.soc_avg, g.soc_min, g.soc_max, g.grid_in_w_avg, g.grid_out_w_avg, g.batt_pos_w_avg, g.batt_neg_w_avg
    from (
      select plant_id, (ts / 300) * 300 as b, count(*) as n,
             count(*) filter (where coalesce(source, 'poller') = 'poller') as n_poller,
             -- the brand's refill (SOLAR-732)
             count(*) filter (where source in ('plantfeed', 'invhistory')) as n_refill,
             avg(pv_w) as pv_w_avg, min(pv_w) as pv_w_min, max(pv_w) as pv_w_max,
             avg(load_w) as load_w_avg, min(load_w) as load_w_min, max(load_w) as load_w_max,
             avg(batt_w) as batt_w_avg, min(batt_w) as batt_w_min, max(batt_w) as batt_w_max,
             avg(grid_w) as grid_w_avg, min(grid_w) as grid_w_min, max(grid_w) as grid_w_max,
             avg(soc) as soc_avg, min(soc) as soc_min, max(soc) as soc_max,
             avg(greatest(grid_w, 0)) as grid_in_w_avg, avg(greatest(-grid_w, 0)) as grid_out_w_avg,
             avg(greatest(batt_w, 0)) as batt_pos_w_avg, avg(greatest(-batt_w, 0)) as batt_neg_w_avg
        from public.agg_minute
       where ts < cutoff and plant_id is not null
         and plant_id not in (select q.plant_id from private.history_delete_queue q)   -- 0277
       group by plant_id, (ts / 300) * 300) g
    -- of those refill minutes, the ones each inverter had also read itself (a refill can replace a
    -- minute read in part): its own five-minute row counts them already (SOLAR-732). The minute
    -- readings are still kept: they are rolled up a day later (rollup_old_days)
    left join (
      select x.plant_id, x.b, jsonb_object_agg(x.sn, x.n) as m
        from (select a.plant_id, (a.ts / 300) * 300 as b, r.sn, count(distinct a.ts / 60) as n
                from public.agg_minute a
                join public.readings r on r.plant_id = a.plant_id
                                      and r.ts >= a.ts - a.ts % 60 and r.ts < a.ts - a.ts % 60 + 60
               where a.ts < cutoff and r.ts < cutoff and a.plant_id is not null and a.source in ('plantfeed', 'invhistory')
               group by 1, 2, 3) x
       group by 1, 2) o on o.plant_id = g.plant_id and o.b = g.b
    -- by inverter, so each probe is a primary-key lookup (plant_id, sn, ts)
    left join lateral (select f.ts as b from plants.inverter_info i
                         join public.readings_5m f on f.plant_id = g.plant_id and f.sn = i.sn and f.ts = g.b
                        where i.plant_id = g.plant_id and g.n_refill > 0 limit 1) r5 on true
  on conflict do nothing;
  get diagnostics made = row_count;

  delete from public.agg_minute where ts < cutoff and plant_id is not null;
  get diagnostics gone = row_count;
  return jsonb_build_object('buckets', made, 'minutes', gone);
end $function$;
