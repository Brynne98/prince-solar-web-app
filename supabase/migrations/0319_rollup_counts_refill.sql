-- ============================================================================
-- 0319 — a rolled-up day credits each inverter with its own minutes only (SOLAR-732).
--
-- agg_5m kept n and n_poller per five minutes, so plants.slice_coverage guessed the brand's
-- refill as n minus the larger of n_poller and the busiest inverter's minutes. Inverter A
-- reading minutes 0-1 and B minutes 2-3 (partial rows, n_poller 0) with minute 4 refilled gave
-- each 5 minutes, not 3, and a day with gaps on one inverter could pass the trend's 90% rule.
-- Now the rollup counts the refill minutes (plantfeed, invhistory) in n_refill, and
-- slice_coverage adds those. Rows rolled up before this keep the old guess (their minutes are
-- gone): n_refill null.
-- Grants unchanged (create or replace keeps them; a new column takes the table's grants).
-- ============================================================================

alter table public.agg_5m add column n_refill smallint;
comment on column public.agg_5m.n_refill is 'minutes of the five from the brand''s refill (plantfeed, invhistory); null: rolled up before 0319 (SOLAR-732)';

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
    (plant_id, ts, n, n_poller, n_refill,
     pv_w_avg, pv_w_min, pv_w_max, load_w_avg, load_w_min, load_w_max,
     batt_w_avg, batt_w_min, batt_w_max, grid_w_avg, grid_w_min, grid_w_max,
     soc_avg, soc_min, soc_max, grid_in_w_avg, grid_out_w_avg, batt_pos_w_avg, batt_neg_w_avg)
  select plant_id, (ts / 300) * 300, count(*),
         count(*) filter (where coalesce(source, 'poller') = 'poller'),
         count(*) filter (where source in ('plantfeed', 'invhistory')),   -- the brand's refill (SOLAR-732)
         avg(pv_w), min(pv_w), max(pv_w), avg(load_w), min(load_w), max(load_w),
         avg(batt_w), min(batt_w), max(batt_w), avg(grid_w), min(grid_w), max(grid_w),
         avg(soc), min(soc), max(soc),
         avg(greatest(grid_w, 0)), avg(greatest(-grid_w, 0)),
         avg(greatest(batt_w, 0)), avg(greatest(-batt_w, 0))
    from public.agg_minute
   where ts < cutoff and plant_id is not null
     and plant_id not in (select q.plant_id from private.history_delete_queue q)   -- 0277
   group by plant_id, (ts / 300) * 300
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
  -- the brand's refill minutes of five, as the rollup counted them (SOLAR-732); a row rolled up
  -- before it did: the minutes neither the poller nor the busiest inverter account for
  frec as (
    select f.ts as b, coalesce(f.n_refill, greatest(f.n - greatest(coalesce(f.n_poller, 0), coalesce(o.n, 0)), 0))::double precision as n
      from public.agg_5m f
      left join (select o.b, max(greatest(o.mn, o.fn)) as n from own o group by 1) o on o.b = f.ts
     where f.plant_id = p_plant and f.ts >= p_lo and f.ts <= p_cut),
  per as (
    select k.sn, least(greatest(coalesce(o.mn, 0), coalesce(o.fn, 0) * z.fr) + greatest(coalesce(m.n, 0), coalesce(f.n, 0) * z.fr),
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
