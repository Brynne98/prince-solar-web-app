-- SOLAR-790 plan 2: what the old 5-minute tables (and the raw days past 8, which the rollup now drops
-- with no copy) hold, per plant and plant-local day, against the blocks. READ ONLY.
-- One row per source, plant and day: the source's 5-minute slots, how many of them the blocks hold,
-- and kWh both sides (pv, load, bought, sold; info: the methods differ). verdict: ok, short (blocks hold
-- under 90% of the slots) or missing (none). scripts/old-tables-compare.mjs exits 1 on any short or missing.
-- Plain SQL, no function of ours: the read-only role may call none (plants.tz, plants.batt_temp,
-- plants.block_sums are written out here as they are).
with
cut as (select extract(epoch from now())::bigint - 8 * 86400 as raw_cut),
tzs as (
  select p.id as plant_id, coalesce(p.time_zone, (select m.default_time_zone from billing.markets m order by m.code limit 1)) as tz
    from plants.plants p
),
src as (
  -- the plant's slots and kWh from each old source
  select 'agg_minute' as source, a.plant_id, a.ts - a.ts % 300 as slot, null::text as sn,
         a.pv_w / 60.0 as pv, a.load_w / 60.0 as ld, greatest(a.grid_w, 0) / 60.0 as gin, greatest(-a.grid_w, 0) / 60.0 as gout
    from public.agg_minute a where a.plant_id is not null
  union all
  select 'agg_5m', f.plant_id, f.ts, null, f.pv_w_avg * 5 / 60.0, f.load_w_avg * 5 / 60.0,
         f.grid_in_w_avg * 5 / 60.0, f.grid_out_w_avg * 5 / 60.0
    from public.agg_5m f
  union all
  select 'readings_5m', r.plant_id, r.ts, r.sn, r.pv_w_avg * 5 / 60.0, r.load_w_avg * 5 / 60.0,
         r.grid_in_w_avg * 5 / 60.0, r.grid_out_w_avg * 5 / 60.0
    from public.readings_5m r
  union all
  select 'raw_readings_past_8d', r.plant_id, r.ts - r.ts % 300, r.sn, null, null, null, null
    from public.readings r, cut where r.ts < cut.raw_cut and r.plant_id is not null
),
src_day as (
  select s.source, s.plant_id, (to_timestamp(s.slot) at time zone coalesce((select z.tz from tzs z where z.plant_id = s.plant_id), 'Africa/Johannesburg'))::date as day,
         count(distinct s.slot) as slots,
         count(distinct s.slot) filter (where exists (select 1 from plants.inverter_5m b
                                                        where b.plant_id = s.plant_id and b.ts = s.slot)) as held,
         round((sum(s.pv) / 1000)::numeric, 2) as pv, round((sum(s.ld) / 1000)::numeric, 2) as load,
         round((sum(s.gin) / 1000)::numeric, 2) as bought, round((sum(s.gout) / 1000)::numeric, 2) as sold
    from (select distinct on (source, plant_id, slot, sn) * from src) s
   group by 1, 2, 3
),
-- strings: each string's slots, held when the string has a block there
str as (
  select 'strings_5m' as source, f.plant_id, f.sn, f.no, f.ts as slot from public.strings_5m f
  union all
  select 'raw_strings_past_8d', s.plant_id, s.sn, s.no, s.ts - s.ts % 300 from public.strings s, cut where s.ts < cut.raw_cut and s.plant_id is not null
),
str_day as (
  select x.source, x.plant_id, (to_timestamp(x.slot) at time zone coalesce((select z.tz from tzs z where z.plant_id = x.plant_id), 'Africa/Johannesburg'))::date as day,
         count(*) as slots,
         count(*) filter (where exists (select 1 from plants.string_5m b
                                         where b.plant_id = x.plant_id and b.ts = x.slot and b.sn = x.sn and b.no = x.no)) as held
    from (select distinct source, plant_id, sn, no, slot from str) x
   group by 1, 2, 3
),
-- temperatures: each inverter's slots with an AC temperature, held when it has a block there (0418 fills
-- the block's temperatures from these rows where it has none)
tmp_day as (
  select 'inverter_history_5m' as source, h.plant_id, (to_timestamp(h.ts) at time zone coalesce((select z.tz from tzs z where z.plant_id = h.plant_id), 'Africa/Johannesburg'))::date as day,
         count(*) as slots,
         count(*) filter (where exists (select 1 from plants.inverter_5m b
                                         where b.plant_id = h.plant_id and b.sn = h.sn and b.ts = h.ts)) as held
    from public.inverter_history_5m h where h.ac_max is not null
   group by 1, 2, 3
),
-- battery temperatures (readings_5m's hottest, email_hot_days): slots with one, held when the inverter has a
-- block there (0418 fills its batt_c_max where it has none)
bt_day as (
  select 'readings_5m_batt_temp' as source, r.plant_id, (to_timestamp(r.ts) at time zone coalesce((select z.tz from tzs z where z.plant_id = r.plant_id), 'Africa/Johannesburg'))::date as day,
         count(*) as slots,
         count(*) filter (where exists (select 1 from plants.inverter_5m b
                                         where b.plant_id = r.plant_id and b.sn = r.sn and b.ts = r.ts)) as held
    from public.readings_5m r where r.batt_temp_c_max > -40 and r.batt_temp_c_max < 100 and r.batt_temp_c_max <> 0
   group by 1, 2, 3
),
alld as (
  select source, plant_id, day, slots, held, pv, load, bought, sold from src_day
  union all select source, plant_id, day, slots, held, null, null, null, null from str_day
  union all select source, plant_id, day, slots, held, null, null, null, null from tmp_day
  union all select source, plant_id, day, slots, held, null, null, null, null from bt_day
),
-- the blocks' kWh that day as plants.block_sums sums them: the inverters' blocks, or where history was
-- stored summed (sn '', not a rest block) that one; bought and sold from the plant's blocks
bd as (
  select d.plant_id, d.day,
         extract(epoch from (d.day::timestamp at time zone coalesce((select z.tz from tzs z where z.plant_id = d.plant_id), 'Africa/Johannesburg')))::bigint as lo,
         extract(epoch from ((d.day + 1)::timestamp at time zone coalesce((select z.tz from tzs z where z.plant_id = d.plant_id), 'Africa/Johannesburg')))::bigint as hi
    from (select distinct plant_id, day from alld where pv is not null) d
),
bk as (
  select bd.plant_id, bd.day,
         (select sum(b.pv_wh) from plants.inverter_5m b
           where b.plant_id = bd.plant_id and b.ts >= bd.lo and b.ts < bd.hi
             and (b.sn = '' or not exists (select 1 from plants.inverter_5m x where x.plant_id = b.plant_id and x.ts = b.ts and x.sn = '' and not x.rest))) as pv,
         (select sum(b.load_wh) from plants.inverter_5m b
           where b.plant_id = bd.plant_id and b.ts >= bd.lo and b.ts < bd.hi
             and (b.sn = '' or not exists (select 1 from plants.inverter_5m x where x.plant_id = b.plant_id and x.ts = b.ts and x.sn = '' and not x.rest))) as load,
         (select sum(g.bought_wh) from plants.plant_5m g where g.plant_id = bd.plant_id and g.ts >= bd.lo and g.ts < bd.hi) as bought,
         (select sum(g.sold_wh) from plants.plant_5m g where g.plant_id = bd.plant_id and g.ts >= bd.lo and g.ts < bd.hi) as sold
    from bd
)
select d.source, d.plant_id::text as plant, d.day::text as day, d.slots, d.held,
       case when d.held = 0 then 'missing' when d.held < 0.9 * d.slots then 'short' else 'ok' end as verdict,
       d.pv, d.load, d.bought, d.sold,
       round((k.pv / 1000)::numeric, 2) as blk_pv, round((k.load / 1000)::numeric, 2) as blk_load,
       round((k.bought / 1000)::numeric, 2) as blk_bought, round((k.sold / 1000)::numeric, 2) as blk_sold
  from alld d
  left join bk k on k.plant_id = d.plant_id and k.day = d.day and d.pv is not null
 order by d.source, d.plant_id, d.day;
