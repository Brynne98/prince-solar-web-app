-- ============================================================================
-- 0319 — a rolled-up day credits each inverter with its own minutes only (SOLAR-732).
--
-- agg_5m kept n and n_poller per five minutes, so plants.slice_coverage guessed the brand's
-- refill as n minus the larger of n_poller and the busiest inverter's minutes. Inverter A
-- reading minutes 0-1 and B minutes 2-3 (partial rows, n_poller 0) with minute 4 refilled gave
-- each 5 minutes, not 3, and a day with gaps on one inverter could pass the trend's 90% rule.
-- Now the rollup counts the refill minutes (plantfeed, invhistory) in n_refill, and in
-- refill_read the ones each inverter had also read (a refill can replace a minute read in part;
-- the minute readings are rolled up a day after agg_minute; when they already are, both stay
-- null). slice_coverage adds n_refill less the inverter's refill_read. Rows rolled up before
-- this keep the old guess (n_refill null).
-- Grants unchanged (create or replace keeps them; new columns take the table's grants).
-- ============================================================================

alter table public.agg_5m add column n_refill smallint, add column refill_read jsonb;
comment on column public.agg_5m.n_refill is 'minutes of the five from the brand''s refill (plantfeed, invhistory); null: not known (rolled up before 0319, or after the minute readings) (SOLAR-732)';
-- the rollup looks up a plant's inverters for each refill bucket
create index if not exists inverters_plant_id_idx on private.inverters (plant_id);
comment on column public.agg_5m.refill_read is 'inverter serial -> refill minutes of the five it had also read itself (SOLAR-732)';

CREATE OR REPLACE FUNCTION private.agg_minute_rollup(p_days integer DEFAULT 61)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  cutoff bigint := ((extract(epoch from now())::bigint - p_days * 86400) / 300) * 300;
  made bigint; gone bigint;
begin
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

CREATE OR REPLACE FUNCTION plants.slice_coverage(p_plant bigint, p_lo bigint, p_cut bigint)
 RETURNS TABLE(sn text, n double precision)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- each inverter's minutes, per five minutes: its own, the brand's refill on top only for the
  -- minutes it lacks, never more than the minutes of the five that fall in the slice (SOLAR-730)
  with own as (
    select i.sn, x.b, sum(x.mn) as mn, sum(x.fn) as fn
      from plants.inverter_info i
      cross join lateral (
        select r.ts - r.ts % 300 as b, count(distinct r.ts - r.ts % 60)::double precision as mn, 0::double precision as fn
          from public.readings r
         where r.sn = i.sn and r.plant_id = p_plant and r.ts >= p_lo and r.ts <= p_cut group by 1
        union all
        select f.ts, 0, coalesce(f.n, 0) from public.readings_5m f
         where f.sn = i.sn and f.plant_id = p_plant and f.ts >= p_lo and f.ts <= p_cut) x
     where i.plant_id = p_plant
     group by 1, 2),
  mrec as (
    select i.sn, a.ts - a.ts % 300 as b, count(distinct a.ts - a.ts % 60)::double precision as n
      from plants.inverter_info i
      join public.agg_minute a on a.plant_id = p_plant and a.ts >= p_lo and a.ts <= p_cut and a.source in ('plantfeed', 'invhistory')
     where i.plant_id = p_plant
       and not exists (select 1 from public.readings r
                        where r.sn = i.sn and r.plant_id = p_plant
                          and r.ts >= a.ts - a.ts % 60 and r.ts < a.ts - a.ts % 60 + 60)
     group by 1, 2),
  -- the brand's refill minutes of five as the rollup counted them, less the ones an inverter had
  -- read itself (SOLAR-732); a row rolled up before 0319 (n_refill null): the minutes neither the
  -- poller nor the busiest inverter account for
  frec as (
    select f.ts as b, f.refill_read as rr, f.n_refill is not null as exact,
           coalesce(f.n_refill, greatest(f.n - greatest(coalesce(f.n_poller, 0), coalesce(o.n, 0)), 0))::double precision as n
      from public.agg_5m f
      left join (select o.b, max(greatest(o.mn, o.fn)) as n from own o group by 1) o on o.b = f.ts
     where f.plant_id = p_plant and f.ts >= p_lo and f.ts <= p_cut),
  per as (
    select k.sn, least(greatest(coalesce(o.mn, 0), coalesce(o.fn, 0) * z.fr)
                       + greatest(coalesce(m.n, 0), coalesce(case when f.exact then greatest(f.n - coalesce((f.rr->>k.sn)::double precision, 0), 0)
                                                                  else f.n end, 0) * z.fr),
                       5 * z.fr) as n
      from (select o.sn, o.b from own o
            union select m.sn, m.b from mrec m
            union select i.sn, f.b from frec f cross join plants.inverter_info i where i.plant_id = p_plant and f.n > 0) k
      left join own o on o.sn = k.sn and o.b = k.b
      left join mrec m on m.sn = k.sn and m.b = k.b
      left join frec f on f.b = k.b
      -- the part of the five minutes up to the slice's last minute
      cross join lateral (select least(1.0, (p_cut - p_cut % 60 - k.b + 60) / 300.0) as fr) z)
  select i.sn, coalesce(sum(p.n), 0)
    from plants.inverter_info i
    left join per p on p.sn = i.sn
   where i.plant_id = p_plant
   group by i.sn
$function$;

