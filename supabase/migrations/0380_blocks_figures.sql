-- SOLAR-790 step 3, the figures' part, audit item 3 and SOLAR-810. The figures read the 5-minute blocks, not the
-- minute rows: plants.block_sums (the one sum of a plant's blocks; replaces plants.minute_sums, which
-- goes) for today (plants.now_build: the open block the builder's, to the latest reading; sums kept
-- only for blocks over 35 min old, summed again when one of them is built again) and a day's totals (plants.day_figures: no longer only within the
-- fortnight, as blocks are kept); the day's flows split per block (plants.day_flows_raw); today's
-- trend's matching slice and its coverage (plants.slice_energy, plants.slice_coverage); a plant's
-- days, first day, and days whose blocks were built again after their row (plants.past_days).
-- The day check leaves out the grid of summed blocks (the brand's sum, not ours: plants.day_check).
-- Every figure reads the blocks through plants.block_rows: a block stored summed (sn = '') stands for
-- the plant's 5 minutes while it is there, its battery stored "+ = charging" whatever the sign
-- setting (2b's are turned round here). The plant feed's minutes become such blocks where the
-- inverters' own do not all cover them (plants.minute_blocks, from history.bank_minutes, under the
-- builder's lock); plants.blocks_build drops one once every inverter and the plant's grid cover as
-- much, and keeps its grid until then. Non-final day rows that have blocks are built again from them.
-- The builder counts a known inverter with nothing in 2 days as a ghost, so it does not hold the
-- plant's grid open. Today's trend is worked out at every build from the today the tile shows
-- (SOLAR-810; week, month, year still every 5 minutes, plants.now_figures).
-- The string check reads 15 days of string blocks (public.api_string_health).
-- Item 3: a whole month with a day missing counts the brand's month row in plants.period_figures
-- only; plants.now_base's copy of the rule goes.
-- Which inverters a plant has per block is stored as spans (plants.inverter_spans, filled here from the
-- evidence kept): opened and widened by the readings' and samples' triggers (plants.spans_seen);
-- a removed inverter counts 2 days past its last evidence; plants.block_inverters reads them; the nightly
-- day check flags an inverter's block outside its spans.
-- Going back: the functions as 0379 left them, plants.minute_sums from 0370, drop plants.block_rows,
-- plants.block_sums and plants.minute_blocks; drop the spans' triggers, functions and table; turn the summed blocks' battery round again (backup in
-- ~/Backups/prince-solar/). The dropped rows are derived (their minutes are in agg_minute).

begin;
set local lock_timeout = '5s';

-- SOLAR-790: which inverters a plant has, stored as spans (plants.block_inverters reads them; the
-- evidence scan goes). One row per stretch an inverter reported on a plant: from_ts the block of its
-- first evidence, last_ts the block of its newest; it counts to 2 days after last_ts (a removed
-- inverter too: the plant's grid is "not measured" for those 2 days). Written by plants.spans_seen
-- from the readings' and samples' triggers.
create table if not exists plants.inverter_spans (
  plant_id bigint not null,
  sn text not null,
  from_ts bigint not null,
  last_ts bigint not null,
  primary key (plant_id, sn, from_ts),
  check (last_ts >= from_ts)
);
alter table plants.inverter_spans enable row level security;
revoke all on plants.inverter_spans from public, anon, authenticated;

CREATE OR REPLACE FUNCTION plants.spans_seen(p_plant bigint, p_sn text, p_from bigint, p_last bigint)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
-- SOLAR-790: evidence of one inverter on a plant from p_from to p_last (epoch s) into its spans
-- (plants.inverter_spans, read by plants.block_inverters). Times are kept as the start of their
-- 5-minute block. A span within 2 days of the evidence, either side, takes it in (two such spans
-- become one); with none, a new span starts.
declare
  f bigint := p_from - p_from % 300;
  l bigint := p_last - p_last % 300;
  nf bigint; nl bigint;
begin
  if p_plant is null or coalesce(p_sn, '') = '' or p_from is null or p_last is null or l < f then return; end if;
  -- nothing new (most polls: a block the span already holds)
  if exists (select 1 from plants.inverter_spans s
              where s.plant_id = p_plant and s.sn = p_sn and s.from_ts <= f and s.last_ts >= l) then
    return;
  end if;
  perform pg_advisory_xact_lock(hashtext('plants.inverter_spans'), hashtext(p_plant::text || '/' || p_sn));
  with gone as (
    delete from plants.inverter_spans s
     where s.plant_id = p_plant and s.sn = p_sn
       and s.from_ts <= l + 2 * 86400 and s.last_ts >= f - 2 * 86400
    returning s.from_ts, s.last_ts)
  select least(f, min(g.from_ts)), greatest(l, max(g.last_ts)) into nf, nl from gone g;
  insert into plants.inverter_spans (plant_id, sn, from_ts, last_ts) values (p_plant, p_sn, nf, nl);
end $function$;;

;

CREATE OR REPLACE FUNCTION plants.spans_evidence(p_plant bigint DEFAULT NULL::bigint, p_since bigint DEFAULT NULL::bigint)
 RETURNS TABLE(plant_id bigint, sn text, from_ts bigint, last_ts bigint)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- SOLAR-790: the evidence kept, per inverter, as stretches split where nothing came for over 2 days
  -- (one plant, or all when p_plant is null): its blocks with time covered, its readings dated as
  -- plants.blocks_build dates them (one per upload: a read whose upload time repeats the one before
  -- is no new evidence; the upload's time when within 30 min before the read or a minute after, else
  -- the read) and its samples with power or a grid vote. With p_since: readings from then only (the
  -- read before each, however old, still tells a repeated upload time), no blocks or samples (the migration's
  -- catch-up). The spans' first fill, and what the triggers would have written (tests)
  with ev as (
    select k.plant_id, k.sn, k.ts as b from plants.inverter_5m k
     where p_since is null and k.sn <> '' and k.covered_s > 0 and (p_plant is null or k.plant_id = p_plant)
    union
    select r.plant_id, r.sn, t - t % 300
      from (select r.plant_id, r.sn, r.ts, r.device_time,
                   -- the read before; the first in a catch-up's window looks it up, however old
                   case when p_since is not null and lag(r.ts) over (partition by r.plant_id, r.sn order by r.ts) is null
                        then (select p.device_time from public.readings p
                               where p.sn = r.sn and p.plant_id = r.plant_id and p.ts < r.ts order by p.ts desc limit 1)
                        else lag(r.device_time) over (partition by r.plant_id, r.sn order by r.ts) end as prev,
                   extract(epoch from (private.device_ts(r.device_time) at time zone plants.tz(r.plant_id)))::bigint as dev
              from public.readings r
             where r.plant_id is not null and coalesce(r.sn, '') <> '' and (p_plant is null or r.plant_id = p_plant)
               and (p_since is null or r.ts >= p_since - 2 * 86400)) r
     cross join lateral (select case when r.dev between r.ts - 1800 and r.ts + 60 then r.dev else r.ts end as t) x
     where (r.device_time is null or r.device_time is distinct from r.prev) and (p_since is null or r.ts >= p_since)
    union
    select h.plant_id, h.sn, h.ts - h.ts % 300
      from public.inverter_history h
     where p_since is null and h.plant_id is not null and coalesce(h.sn, '') <> '' and (p_plant is null or h.plant_id = p_plant)
       and (h.pv_w is not null or h.load_w is not null or h.grid_w is not null or h.batt_w is not null
            or h.grid_v is not null or h.grid_fac_hz is not null)),
  isl as (
    select e.*, sum(e.brk) over (partition by e.plant_id, e.sn order by e.b) as n
      from (select ev.*, case when ev.b - lag(ev.b) over (partition by ev.plant_id, ev.sn order by ev.b) <= 2 * 86400 then 0 else 1 end as brk
              from ev) e)
  select isl.plant_id, isl.sn, min(isl.b), max(isl.b) from isl group by isl.plant_id, isl.sn, isl.n
$function$;;

CREATE OR REPLACE FUNCTION plants.spans_on_readings()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
-- SOLAR-790: the poll's readings (public.readings, after each insert statement) as evidence of their
-- inverters (plants.spans_seen), dated as plants.blocks_build dates them: one per upload, so a read
-- whose upload time repeats the inverter's newest read kept, however old (a logger stuck on one
-- upload, Neon re-check 9; one back after days with its last upload cached, Sol re-check 10) is no
-- new evidence; the upload's time when within 30 min before the read or a minute after,
-- else the read (a wrong clock: re-check 10). Serials in sorted order, so two saves lock their spans
-- in the same order.
begin
  perform plants.spans_seen(x.plant_id, x.sn, min(x.t), max(x.t))
     from (select n.plant_id, n.sn,
                  case when d.dev between n.ts - 1800 and n.ts + 60 then d.dev else n.ts end as t
             from new_rows n
            cross join lateral (select extract(epoch from (private.device_ts(n.device_time) at time zone plants.tz(n.plant_id)))::bigint as dev) d
            where n.plant_id is not null and coalesce(n.sn, '') <> ''
              and (n.device_time is null
                   -- the read before: in the 2 days before (one partition or two), else the newest kept
                   or n.device_time is distinct from coalesce(
                        (select p.device_time from public.readings p
                          where p.sn = n.sn and p.plant_id = n.plant_id and p.ts < n.ts and p.ts >= n.ts - 2 * 86400
                          order by p.ts desc limit 1),
                        (select p.device_time from public.readings p
                          where p.sn = n.sn and p.plant_id = n.plant_id and p.ts < n.ts - 2 * 86400
                          order by p.ts desc limit 1)))) x
    group by x.plant_id, x.sn
    order by x.plant_id, x.sn;
  return null;
end $function$;;

CREATE OR REPLACE FUNCTION plants.spans_on_history()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
-- SOLAR-790: the day step's samples (public.inverter_history, after each insert or update statement)
-- as evidence of their inverters (plants.spans_seen): samples with power or a grid vote only (a
-- failed inverter-day banks temperatures, which say nothing). Samples more than 2 days apart are
-- separate evidence. A day imported for a serial with no span reaching into that day starts at the
-- day's start (the plant's time), so a new plant's import, newest day first, counts the serial for
-- the whole day and the plant feed fills what it missed. On a day a span already reaches (an install
-- day, a refill, the hourly grid votes) samples count from their own time, so an inverter added at
-- noon does not count from midnight (re-check 10).
begin
  perform plants.spans_seen(z.plant_id, z.sn,
                            case when exists (select 1 from plants.inverter_spans s
                                               where s.plant_id = z.plant_id and s.sn = z.sn and s.from_ts < z.d1
                                                 and s.last_ts + 2 * 86400 >= z.d0)
                                 then z.t0 else z.d0 end,
                            z.t1)
     from (select y.plant_id, y.sn, y.isl, min(y.ts) as t0, max(y.ts) as t1,
                  public.day_start_epoch_tz(y.day, plants.tz(y.plant_id)) as d0,
                  public.day_start_epoch_tz(y.day + 1, plants.tz(y.plant_id)) as d1
             from (select x.*, (to_timestamp(min(x.ts) over (partition by x.plant_id, x.sn, x.isl)) at time zone plants.tz(x.plant_id))::date as day
                     from (select w.*, sum(w.brk) over (partition by w.plant_id, w.sn order by w.ts) as isl
                             from (select v.plant_id, v.sn, v.ts,
                                          case when v.prev is not null and v.ts - v.prev <= 2 * 86400 then 0 else 1 end as brk
                                     from (select n.plant_id, n.sn, n.ts, lag(n.ts) over (partition by n.plant_id, n.sn order by n.ts) as prev
                                             from new_rows n
                                            where n.plant_id is not null and coalesce(n.sn, '') <> ''
                                              and (n.pv_w is not null or n.load_w is not null or n.grid_w is not null or n.batt_w is not null
                                                   or n.grid_v is not null or n.grid_fac_hz is not null)) v) w) x) y
            group by y.plant_id, y.sn, y.isl, y.day) z
    order by z.plant_id, z.sn, z.isl;
  return null;
end $function$;;

revoke all on function plants.spans_seen(bigint, text, bigint, bigint), plants.spans_evidence(bigint, bigint),
  plants.spans_on_readings(), plants.spans_on_history()
  from public, anon, authenticated;
-- create or replace trigger: share row exclusive, so readers never wait (Neon re-check 10).
-- the samples' triggers first: a day step writing while the backfill runs waits (its 1 s lock
-- wait fails the step, which is tried again), so its samples go through the trigger's own rule
create or replace trigger spans_on_history_ins after insert on public.inverter_history
  referencing new table as new_rows for each statement execute function plants.spans_on_history();
create or replace trigger spans_on_history_upd after update on public.inverter_history
  referencing new table as new_rows for each statement execute function plants.spans_on_history();

-- the spans so far, from the evidence kept (plants.spans_evidence; ~8 s on production)
insert into plants.inverter_spans (plant_id, sn, from_ts, last_ts)
select e.plant_id, e.sn, e.from_ts, e.last_ts from plants.spans_evidence() e
on conflict do nothing;



CREATE OR REPLACE FUNCTION plants.block_rows(p_plant bigint, p_from bigint, p_to bigint)
 RETURNS TABLE(ts bigint, sn text, covered_s smallint, pv_wh real, load_wh real, chg_wh real, dis_wh real)
 LANGUAGE sql
 STABLE
AS $function$
  -- SOLAR-790: the one read of a plant's inverter blocks that start in [p_from, p_to), as every figure
  -- counts them. A block of history stored summed (sn = '') stands for the plant's whole 5 minutes
  -- while it is there; the inverters' own blocks at that time wait (plants.blocks_build drops the
  -- summed block once every inverter covers as much). Battery in (chg) and out (dis): an inverter's
  -- block by the plant's sign setting; a summed block is stored "+ = charging" whatever the setting.
  -- No search_path and no security definer, so the callers' queries take it in
  select b.ts, b.sn, b.covered_s, b.pv_wh, b.load_wh,
         case when b.sn <> '' and o.pos_out then b.batt_neg_wh else b.batt_pos_wh end,
         case when b.sn <> '' and o.pos_out then b.batt_pos_wh else b.batt_neg_wh end
    from plants.inverter_5m b,
         (select coalesce((select s.batt_positive_means from plants.settings s where s.plant_id = p_plant), 'discharging') = 'discharging' as pos_out) o
   where b.plant_id = p_plant and b.ts >= p_from and b.ts < p_to
     and (b.sn = '' or not exists (select 1 from plants.inverter_5m x where x.plant_id = p_plant and x.ts = b.ts and x.sn = ''))
$function$;;

CREATE OR REPLACE FUNCTION plants.block_inverters(p_plant bigint, p_from bigint, p_to bigint)
 RETURNS TABLE(blk bigint, sn text)
 LANGUAGE sql
 STABLE
AS $function$
  -- SOLAR-790: the one rule for which inverters a plant has, per 5-minute block in [p_from, p_to)
  -- (plants.blocks_build, plants.minute_blocks): an inverter counts for a block inside one of its
  -- spans (plants.inverter_spans): from its first evidence's block to 2 days after its last (a
  -- silent one still holds the plant's grid open; one removed or replaced the same, then a ghost,
  -- SOLAR-555). The spans are written where the facts arise (plants.spans_seen: the poll's
  -- readings, the day step's samples), so a live build, a nightly rebuild and an import get the same
  -- answer. No search_path and no security definer, so the callers' queries take it in
  select distinct g.blk, s.sn
    from plants.inverter_spans s
   cross join lateral generate_series(greatest(s.from_ts, p_from - p_from % 300),
                                      least(s.last_ts + 2 * 86400, p_to - 1), 300) g(blk)
   where s.plant_id = p_plant
     and s.from_ts < p_to
     and s.last_ts + 2 * 86400 >= p_from - p_from % 300
$function$;;

CREATE OR REPLACE FUNCTION plants.block_sums(p_plant bigint, p_from bigint, p_to bigint, p_kept jsonb DEFAULT NULL::jsonb)
 RETURNS TABLE(k bigint, pv double precision, load double precision, imp double precision, exp double precision, chg double precision, dischg double precision)
 LANGUAGE sql
 STABLE
AS $function$
  -- SOLAR-790: the one sum of a plant's 5-minute blocks that start in [p_from, p_to), on top of sums
  -- kept before (p_kept, the same names). The open block is the builder's, to the latest reading.
  -- Watt-minutes (Wh x 60): / 60000 for kWh. Solar, home and battery from the inverter blocks as
  -- plants.block_rows reads them; bought and sold from the plant's net grid (plants.plant_5m). k: the minutes
  -- the inverter blocks cover, every inverter's added, a part minute up; null sums: none.
  -- No search_path and no security definer, so the callers' queries take it in (it is planned once, there)
  select coalesce(ceil(sum(x.k)), 0)::bigint, sum(x.pv), sum(x.load), sum(x.imp), sum(x.exp), sum(x.chg), sum(x.dischg)
    from (select b.covered_s / 60.0 as k, b.pv_wh * 60.0 as pv, b.load_wh * 60.0 as load, null::double precision as imp,
                 null::double precision as exp, b.chg_wh * 60.0 as chg, b.dis_wh * 60.0 as dischg
            from plants.block_rows(p_plant, p_from, p_to) b
          union all
          select 0, null, null, g.bought_wh * 60.0, g.sold_wh * 60.0, null, null
            from plants.plant_5m g where g.plant_id = p_plant and g.ts >= p_from and g.ts < p_to
          union all
          select (p_kept->>'k')::float8, (p_kept->>'pv')::float8, (p_kept->>'load')::float8, (p_kept->>'imp')::float8,
                 (p_kept->>'exp')::float8, (p_kept->>'chg')::float8, (p_kept->>'dischg')::float8 where p_kept is not null) x
$function$;;

CREATE OR REPLACE FUNCTION plants.minute_blocks(p_plant bigint, p_from bigint, p_to bigint)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
-- SOLAR-790: plant minutes the brand gives only summed (the plant feed's refill in public.agg_minute)
-- as blocks of history stored summed (sn = '') and the plant's grid (plants.plant_5m), for each
-- 5-minute block [p_from, p_to) touches that the inverters' own blocks do not all cover as fully
-- (those are plants.blocks_build's, and win). As 2b converted the old tables: covered = the minutes,
-- energy = the minutes' watts / 60, the battery stored as the minutes have it, "+ = charging"
-- (plants.block_rows reads a summed block so, whatever the sign setting). A partial plant minute
-- counts for nothing. A summed block already there is never dropped here (converted history has no
-- minutes; the builder drops one once the inverters and the grid cover it). Returns the blocks written.
declare
  a bigint := p_from - p_from % 300;
  z bigint := p_to + (300 - p_to % 300) % 300;   -- whole blocks
  n int;
begin
  if p_from is null or p_to is null or p_to <= p_from then return 0; end if;
  -- the builder's lock: each would miss the other's uncommitted blocks
  perform pg_advisory_xact_lock(hashtext('plants.blocks'), hashtext(p_plant::text));
  with m as (
    -- a minute with no power reading covers nothing (left out below)
    select x.ts - x.ts % 300 as b, least(count(*), 5) * 60 as cov,
           least(count(x.grid_w), 5) * 60 as gcov,
           sum(x.pv_w) / 60.0 as pv, sum(x.load_w) / 60.0 as load,
           sum(greatest(x.grid_w, 0)) / 60.0 as gpos, sum(greatest(-x.grid_w, 0)) / 60.0 as gneg,
           sum(greatest(x.batt_w, 0)) / 60.0 as bpos, sum(greatest(-x.batt_w, 0)) / 60.0 as bneg,
           (array_agg(x.soc order by x.ts desc) filter (where x.soc is not null))[1] as soc
      from public.agg_minute x
     where x.plant_id = p_plant and x.ts >= a and x.ts < z and x.source is distinct from 'poller_partial'
       and (x.pv_w is not null or x.load_w is not null or x.grid_w is not null or x.batt_w is not null)
     group by 1),
  -- the plant's inverters per block (the one rule)
  inv as materialized (select x.blk, x.sn from plants.block_inverters(p_plant, a, z) x),
  own as (
    -- no summed block there, every one of the plant's inverters has its own block covering as much as
    -- the plant's minutes, and the builder's grid is known as long as the minutes' grid (plants.blocks_build's rule)
    select m.b as ts from m
     where not exists (select 1 from plants.inverter_5m o where o.plant_id = p_plant and o.ts = m.b and o.sn = '')
       and (select count(*) from inv i
             where i.blk = m.b
               and exists (select 1 from plants.inverter_5m k where k.plant_id = p_plant and k.ts = m.b and k.sn = i.sn and k.covered_s >= m.cov))
           >= greatest((select count(*) from inv i where i.blk = m.b), 1)
       and (m.gcov = 0 or exists (select 1 from plants.plant_5m g where g.plant_id = p_plant and g.ts = m.b and g.covered_s >= m.gcov))),
  ins as (
    insert into plants.inverter_5m as o (plant_id, ts, sn, covered_s, live_s, pv_wh, load_wh, grid_pos_wh, grid_neg_wh,
                                         batt_pos_wh, batt_neg_wh, soc_last, voted_s, grid_off_s)
    select p_plant, m.b, '', m.cov, 0, m.pv, m.load, m.gpos, m.gneg, m.bpos, m.bneg, m.soc, 0, 0
      from m where m.b not in (select ts from own)
    on conflict (plant_id, ts, sn) do update set
      covered_s = excluded.covered_s, pv_wh = excluded.pv_wh, load_wh = excluded.load_wh, grid_pos_wh = excluded.grid_pos_wh,
      grid_neg_wh = excluded.grid_neg_wh, batt_pos_wh = excluded.batt_pos_wh, batt_neg_wh = excluded.batt_neg_wh,
      soc_last = excluded.soc_last, built_at = now()
     -- fewer minutes than the block holds (a part refill over converted history) change nothing
     where excluded.covered_s >= o.covered_s
    returning o.ts),
  pins as (
    -- the grid of the summed blocks written, for the minutes with a grid reading
    insert into plants.plant_5m as o (plant_id, ts, covered_s, bought_wh, sold_wh, voted_s, grid_off_s)
    select p_plant, m.b, m.gcov, m.gpos, m.gneg, 0, 0
      from m join ins on ins.ts = m.b where m.gcov > 0
    on conflict (plant_id, ts) do update set
      covered_s = excluded.covered_s, bought_wh = excluded.bought_wh, sold_wh = excluded.sold_wh
     where excluded.covered_s >= o.covered_s)
  select count(*) into n from ins;
  return n;
end $function$;;

CREATE OR REPLACE FUNCTION plants.blocks_build(p_plant bigint, p_from bigint, p_to bigint)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
 SET lock_timeout TO '2s'
 SET plan_cache_mode TO 'force_custom_plan'
AS $function$
-- SOLAR-790: every 5-minute block a reading in [p_from, p_to) touches, recomputed from the raw
-- readings. Returns the inverter blocks written. A block row held by another build fails it in 2 s
-- (a lock error the caller catches; a statement cancel would take the poll's minute with it).
-- Planned on each call: a cached generic plan misjudges the window and ran a 2-day rebuild 3x slower.
declare
  maxcap constant int := 1800;              -- the longest any reading may be held
  nw bigint := extract(epoch from now())::bigint;
  a bigint := p_from - p_from % 300;
  -- holds reach forward; time not yet come is not known
  b bigint := least((p_to + maxcap) - (p_to + maxcap) % 300 + 300, extract(epoch from clock_timestamp())::bigint);
  -- raw readings are complete from here on (kept ~8 days): a rebuild there is the truth; before it a
  -- rebuild may only add
  keep bigint := extract(epoch from now())::bigint - 7 * 86400;
  tz text := plants.tz(p_plant);
  nogrid boolean := coalesce((select s.features_source = 'user' and s.has_grid = false
                                from plants.settings s where s.plant_id = p_plant), false);
  n int;
begin
  if p_from is null or p_to is null or p_to <= p_from or b <= a then return 0; end if;
  -- one build of a plant at a time: a build reading before another's commit would write (or drop)
  -- blocks from the older readings
  perform pg_advisory_xact_lock(hashtext('plants.blocks'), hashtext(p_plant::text));
  -- the clock as of the lock: a transaction that waited for another's build must not cut its blocks
  -- at its own older start
  b := least((p_to + maxcap) - (p_to + maxcap) % 300 + 300, extract(epoch from clock_timestamp())::bigint);
  keep := extract(epoch from clock_timestamp())::bigint - 7 * 86400;

  -- the plant's inverters per block (the one rule)
  with mem as materialized (select x.blk, x.sn from plants.block_inverters(p_plant, a, b) x),
  inv as (select distinct mem.sn from mem),
  -- the strings' inverters too, for their hold (not counted as the plant's inverters)
  -- and an upload read late (after b) for a sample before it
  cap_sn as (select sn from inv union select st.sn from public.strings st where st.plant_id = p_plant and st.ts >= a - 2 * maxcap and st.ts < b + maxcap
             union select r.sn from public.readings r where r.plant_id = p_plant and r.ts >= a - 2 * maxcap and r.ts < b + maxcap),
  cap as (
    -- a reading holds to the next one, at most its inverter's usual upload gap (SOLAR-785, one rule
    -- for live readings and history samples, as of the window's end: private.hold_s)
    select i.sn, least(coalesce(u.hold_s, 360), maxcap) as lc, least(coalesce(h.hold_s, 360), maxcap) as hc
      from cap_sn i left join private.hold_s(p_plant, b, 'live') u on u.sn = i.sn
      left join private.hold_s(p_plant, b, 'history') h on h.sn = i.sn
  ),
  lrun as (
    -- each read, with its upload's time (device time, in the plant's zone) and its run: rows in a
    -- row with one upload time (carried and held minutes) are one upload. A device time that does
    -- not parse does not date the read
    select z.*, sum(z.chg) over (partition by z.sn order by z.ts rows unbounded preceding) as run
      from (select r.*,
                   case when r.device_time is null or r.device_time is distinct from lag(r.device_time) over (partition by r.sn order by r.ts)
                        then 1 else 0 end as chg,
                   extract(epoch from (private.device_ts(r.device_time) at time zone tz))::bigint as dev
              from public.readings r
             -- reads up to half an hour past b still date samples before it (an upload read late)
             where r.plant_id = p_plant and r.ts >= a - 2 * maxcap and r.ts < b + maxcap) z
  ),
  lr as (
    -- one sample per upload: a settled read before a held one (a held read repeats the last
    -- balanced watts), then the first. Its time is the upload's when that is no more than 30 min
    -- before the run's first read and no later than a minute after it (else a wrong clock: the read's)
    select distinct on (y.sn, y.run) y.*,
           case when y.dev between y.t0 - 1800 and y.t0 + 60 then y.dev else y.t0 end as s
      from (select lrun.*, min(lrun.ts) over (partition by lrun.sn, lrun.run) as t0 from lrun) y
     order by y.sn, y.run, (y.held is not null), y.ts
  ),
  lr1 as (
    -- one sample per moment: two uploads dated the same second keep one, a settled read before a
    -- held one, then the later read, so each sample has one next one
    select distinct on (lr.sn, lr.s) lr.* from lr order by lr.sn, lr.s, (lr.held is not null), lr.ts desc
  ),
  live as (
    select x.* from (
      select lr.sn, lr.s, least(coalesce(lead(lr.s) over (partition by lr.sn order by lr.s), b), lr.s + c.lc, b) as e, true as live,
             lr.pv_w::real as pv, lr.load_w::real as load, lr.grid_w::real as grid, lr.batt_power_w::real as batt,
             nullif(lr.batt_soc, 0)::real as soc, nullif(lr.batt_voltage_v, 0)::real as batt_v,
             plants.batt_temp(lr.batt_temp_c)::real as batt_c,
             lr.grid_volt_v::real as grid_v,
             nullif(lr.grid_freq_hz, 0)::real as grid_hz, lr.output_volt_v::real as out_v, nullif(lr.output_freq_hz, 0)::real as out_hz,
             -- L1 over 100 V is On; a dated 0 V or a low voltage is Off; an undated 0 V does not vote
             case when lr.grid_volt_v is not null and (lr.grid_volt_v <> 0 or lr.device_time is not null)
                  then public.grid_live(lr.grid_volt_v) end as present
        from lr1 lr join cap c on c.sn = lr.sn) x
     where x.e > x.s
  ),
  hr as (
    -- the brand's history samples with power or a grid vote (temperature-only rows hold nothing)
    select h.*, lead(h.ts) over (partition by h.sn order by h.ts) as nx
      from public.inverter_history h
     where h.plant_id = p_plant and h.ts >= a - maxcap and h.ts < b
       and (h.pv_w is not null or h.load_w is not null or h.grid_w is not null or h.batt_w is not null
            or h.grid_v is not null or h.grid_fac_hz is not null)
  ),
  hist as (
    -- a history sample holds to the next one, at most its hold (a live reading holding the same moment
    -- is the better one: piece)
    select x.* from (
      select hr.sn, hr.ts as s, least(coalesce(hr.nx, b), hr.ts + c.hc, b) as e,
             false as live,
             hr.pv_w as pv, hr.load_w as load, hr.grid_w as grid, hr.batt_w as batt, nullif(hr.soc, 0) as soc,
             nullif(hr.batt_v, 0) as batt_v, plants.batt_temp(hr.batt_c) as batt_c,
             hr.grid_v, nullif(hr.grid_fac_hz, 0) as grid_hz,
             hr.vac_v as out_v, nullif(hr.fac_hz, 0) as out_hz,
             -- grid volts when the brand has them, else 40 Hz or more is On; an owner with no grid:
             -- the frequency is the inverter's own
             case when nogrid then null when hr.grid_v is not null then public.grid_live(hr.grid_v)
                  when hr.grid_fac_hz is not null then hr.grid_fac_hz >= 40 end as present
        from hr join cap c on c.sn = hr.sn) x
     where x.e > x.s
  ),
  iv as (select * from live union all select * from hist),
  -- the plant's inverters: the known ones, and one whose upload, read late, has a sample here
  invx as (select sn from inv union select sn from live where e > a),
  n_inv as (select mem.blk, count(*) as cnt from mem group by mem.blk),
  bp as (
    -- every moment something changes: a reading starts or stops, a block starts
    select distinct t from (
      select greatest(iv.s, a) as t from iv where iv.e > a
      union all select least(iv.e, b) from iv where iv.e > a
      union all select g from generate_series(a, b, 300) g) z
     where t >= a and t <= b
  ),
  seg as (select t, lead(t) over (order by t) as t2 from bp),
  ev as (
    -- per inverter at each moment: the newest live reading started (with its end: live holds don't
    -- overlap, so the newest ends last) and the newest history sample started
    select z.sn, z.t, z.t2,
           max(z.s) filter (where z.live) over w as ls, max(z.e) filter (where z.live) over w as le,
           max(z.s) filter (where not z.live) over w as hs
      from (select i.sn, sg.t, sg.t2, null::bigint as s, null::bigint as e, null::boolean as live, 1 as k
              from invx i cross join seg sg where sg.t2 is not null
            union all
            select iv.sn, iv.s, null, iv.s, iv.e, iv.live, 0 from iv) z
    window w as (partition by z.sn order by z.t, z.k rows unbounded preceding)
  ),
  piece as materialized (
    select ev.sn, ev.t, (ev.t2 - ev.t)::int as dur, iv.s, iv.live, iv.pv, iv.load, iv.grid, iv.batt, iv.soc,
           iv.batt_v, iv.batt_c, iv.grid_v, iv.grid_hz, iv.out_v, iv.out_hz, iv.present,
           (iv.pv is not null or iv.load is not null or iv.grid is not null or iv.batt is not null) as powered
      -- the live reading while its hold lasts, else the history sample while its hold lasts: history
      -- under a live hold starts where it ends and goes on after a short one
      from ev join iv on iv.sn = ev.sn and iv.live = coalesce(ev.le > ev.t, false)
                     and iv.s = case when ev.le > ev.t then ev.ls else ev.hs end
     where ev.t2 is not null and ev.t < iv.e
  ),
  temps as (
    -- the brand's temperatures and output side, as sampled (not held)
    select h.sn, h.ts - h.ts % 300 as blk, max(h.ac_c) as ac_c_max, min(h.dc_c) as dc_c_min, max(h.dc_c) as dc_c_max,
           min(h.vac_v) as out_v_min, max(h.vac_v) as out_v_max, min(nullif(h.fac_hz, 0)) as out_hz_min, max(nullif(h.fac_hz, 0)) as out_hz_max
      from public.inverter_history h
     where h.plant_id = p_plant and h.ts >= a and h.ts < b
       and (h.ac_c is not null or h.dc_c is not null or h.vac_v is not null or h.fac_hz is not null)
     group by h.sn, h.ts - h.ts % 300
  ),
  k as (
    select p.sn, p.t - p.t % 300 as blk,
           coalesce(sum(p.dur) filter (where p.powered), 0)::smallint as covered_s,
           coalesce(sum(p.dur) filter (where p.powered and p.live), 0)::smallint as live_s,
           (sum(greatest(p.pv, 0) * p.dur) filter (where p.pv is not null) / 3600)::real as pv_wh,
           (sum(greatest(p.load, 0) * p.dur) filter (where p.load is not null) / 3600)::real as load_wh,
           (sum(greatest(p.grid, 0) * p.dur) filter (where p.grid is not null) / 3600)::real as grid_pos_wh,
           (sum(greatest(-p.grid, 0) * p.dur) filter (where p.grid is not null) / 3600)::real as grid_neg_wh,
           (sum(greatest(p.batt, 0) * p.dur) filter (where p.batt is not null) / 3600)::real as batt_pos_wh,
           (sum(greatest(-p.batt, 0) * p.dur) filter (where p.batt is not null) / 3600)::real as batt_neg_wh,
           (array_agg(p.soc order by p.t desc) filter (where p.soc is not null))[1] as soc_last,
           (sum(p.batt_v * p.dur) / nullif(sum(p.dur) filter (where p.batt_v is not null), 0))::real as batt_v_avg,
           max(p.batt_c) as batt_c_max,
           (sum(p.grid_v * p.dur) / nullif(sum(p.dur) filter (where p.grid_v is not null), 0))::real as grid_v_avg,
           min(p.grid_v) as grid_v_min, max(p.grid_v) as grid_v_max,
           min(p.grid_hz) as grid_hz_min, max(p.grid_hz) as grid_hz_max,
           min(p.out_v) filter (where p.live) as out_v_min, max(p.out_v) filter (where p.live) as out_v_max,
           min(p.out_hz) filter (where p.live) as out_hz_min, max(p.out_hz) filter (where p.live) as out_hz_max,
           coalesce(sum(p.dur) filter (where p.present is not null), 0)::smallint as voted_s,
           coalesce(sum(p.dur) filter (where not p.present), 0)::smallint as grid_off_s,
           (min(p.t) filter (where not p.present) - (p.t - p.t % 300))::smallint as off_from,
           (max(p.t + p.dur) filter (where not p.present) - (p.t - p.t % 300))::smallint as off_to
      from piece p
     group by p.sn, p.t - p.t % 300
  ),
  ins as (
    insert into plants.inverter_5m as o (plant_id, ts, sn, covered_s, live_s, pv_wh, load_wh, grid_pos_wh, grid_neg_wh,
      batt_pos_wh, batt_neg_wh, soc_last, batt_v_avg, batt_c_max,
      grid_v_avg, grid_v_min, grid_v_max, grid_hz_min, grid_hz_max,
      out_v_min, out_v_max, out_hz_min, out_hz_max, ac_c_max, dc_c_min, dc_c_max, voted_s, grid_off_s, off_from, off_to,
      pv_total, load_total, grid_in_total, grid_out_total, batt_chg_total, batt_dis_total, built_at)
    select p_plant, coalesce(k.blk, tp.blk), coalesce(k.sn, tp.sn), coalesce(k.covered_s, 0), coalesce(k.live_s, 0),
           k.pv_wh, k.load_wh, k.grid_pos_wh, k.grid_neg_wh,
           k.batt_pos_wh, k.batt_neg_wh, k.soc_last, k.batt_v_avg, k.batt_c_max,
           k.grid_v_avg, k.grid_v_min, k.grid_v_max, k.grid_hz_min, k.grid_hz_max,
           least(k.out_v_min, tp.out_v_min), greatest(k.out_v_max, tp.out_v_max),
           least(k.out_hz_min, tp.out_hz_min), greatest(k.out_hz_max, tp.out_hz_max),
           tp.ac_c_max, tp.dc_c_min, tp.dc_c_max,
           coalesce(k.voted_s, 0), coalesce(k.grid_off_s, 0), k.off_from, k.off_to,
           c.pv_total_kwh, c.load_total_kwh, c.grid_import_total_kwh, c.grid_export_total_kwh, c.batt_chg_total_kwh, c.batt_dischg_total_kwh,
           now()
      from k full join temps tp on tp.sn = k.sn and tp.blk = k.blk
      left join lateral (
        -- the counters of the block's last live reading
        select r.* from public.readings r
         where r.plant_id = p_plant and r.sn = coalesce(k.sn, tp.sn)
           and r.ts >= coalesce(k.blk, tp.blk) and r.ts < coalesce(k.blk, tp.blk) + 300
         order by r.ts desc limit 1) c on true
     where coalesce(k.blk, tp.blk) >= a
     order by 2, 3
    on conflict (plant_id, ts, sn) do update set
      covered_s = excluded.covered_s, live_s = excluded.live_s, pv_wh = excluded.pv_wh, load_wh = excluded.load_wh,
      grid_pos_wh = excluded.grid_pos_wh, grid_neg_wh = excluded.grid_neg_wh, batt_pos_wh = excluded.batt_pos_wh,
      batt_neg_wh = excluded.batt_neg_wh, soc_last = excluded.soc_last, batt_v_avg = excluded.batt_v_avg,
      batt_c_max = excluded.batt_c_max, grid_v_avg = excluded.grid_v_avg,
      grid_v_min = excluded.grid_v_min, grid_v_max = excluded.grid_v_max,
      grid_hz_min = excluded.grid_hz_min, grid_hz_max = excluded.grid_hz_max, out_v_min = excluded.out_v_min,
      out_v_max = excluded.out_v_max, out_hz_min = excluded.out_hz_min, out_hz_max = excluded.out_hz_max,
      ac_c_max = coalesce(excluded.ac_c_max, o.ac_c_max), dc_c_min = coalesce(excluded.dc_c_min, o.dc_c_min),
      dc_c_max = coalesce(excluded.dc_c_max, o.dc_c_max),
      voted_s = excluded.voted_s, grid_off_s = excluded.grid_off_s, off_from = excluded.off_from, off_to = excluded.off_to,
      pv_total = coalesce(excluded.pv_total, o.pv_total), load_total = coalesce(excluded.load_total, o.load_total),
      grid_in_total = coalesce(excluded.grid_in_total, o.grid_in_total), grid_out_total = coalesce(excluded.grid_out_total, o.grid_out_total),
      batt_chg_total = coalesce(excluded.batt_chg_total, o.batt_chg_total), batt_dis_total = coalesce(excluded.batt_dis_total, o.batt_dis_total),
      built_at = excluded.built_at
     -- raw readings complete: the rebuild is the truth; older: only more seconds, or as many with
     -- as many of them live
     where o.ts >= keep or excluded.covered_s > o.covered_s
        or (excluded.covered_s = o.covered_s and excluded.live_s >= o.live_s)
    returning 1
  ),
  -- inside the raw readings' days a block the rebuild left empty goes (rows apart from the upserts')
  idel as (
    delete from plants.inverter_5m o
     where o.plant_id = p_plant and o.ts >= a and o.ts < b and o.ts >= keep and o.sn <> ''
       and not exists (select 1 from k where k.sn = o.sn and k.blk = o.ts)
       and not exists (select 1 from temps tp where tp.sn = o.sn and tp.blk = o.ts)
  ),
  m as (
    -- the plant at each moment: every one of its inverters then (mem) known, or the moment does not
    -- count; its sums are of those inverters only (one outside them, a stale upload, adds nothing:
    -- Neon re-check 10). The grid vote is the newest evidence's: an inverter whose reading started
    -- over a minute before another's newest does not vote
    select p.t, min(p.dur) as dur, sum(p.grid) filter (where p.member) as grid, sum(p.pv) filter (where p.member) as pv,
           sum(p.load) filter (where p.member) as load,
           -- (a moment with none of the plant's inverters is not complete)
           coalesce(count(p.pv) filter (where p.member) = max(c.cnt), false) as pv_in,
           coalesce(count(p.load) filter (where p.member) = max(c.cnt), false) as load_in,
           coalesce(count(p.grid) filter (where p.member) = max(c.cnt), false) as all_in,
           bool_or(p.present) filter (where p.present is not null and p.s >= p.newest - 60) as present
      from (select q.*, max(q.s) filter (where q.present is not null) over (partition by q.t) as newest,
                   mb.sn is not null as member
              from piece q left join mem mb on mb.blk = q.t - q.t % 300 and mb.sn = q.sn) p
      left join n_inv c on c.blk = p.t - p.t % 300
     group by p.t
  ),
  -- a block of history stored summed (sn = '': converted, or the plant feed's minutes) gives way to
  -- the inverters' own once every inverter covers as much of it, and the plant's grid is known as
  -- long as its grid (SOLAR-790); until then it stands for the plant's 5 minutes (plants.block_rows), its grid too (held)
  bdel as (
    delete from plants.inverter_5m o
     where o.plant_id = p_plant and o.sn = '' and o.ts >= a and o.ts < b
       and (select count(*) from k join mem on mem.blk = k.blk and mem.sn = k.sn where k.blk = o.ts and k.covered_s >= o.covered_s)
           >= greatest((select c.cnt from n_inv c where c.blk = o.ts), 1)
       -- the grid as long as the summed block's own (its row in plants.plant_5m; none, an off-grid plant: 0)
       and coalesce((select sum(m.dur) filter (where m.all_in) from m where m.t - m.t % 300 = o.ts), 0)
           >= coalesce((select g.covered_s from plants.plant_5m g where g.plant_id = p_plant and g.ts = o.ts), 0)
    returning o.ts
  ),
  held as (
    select o.ts from plants.inverter_5m o where o.plant_id = p_plant and o.sn = '' and o.ts >= a and o.ts < b
    except select ts from bdel
  ),
  pins as (
  insert into plants.plant_5m as o (plant_id, ts, covered_s, bought_wh, sold_wh, voted_s, grid_off_s, off_from, off_to,
                                    pv_max_w, pv_max_s, load_max_w, load_max_s, grid_max_w, grid_max_s)
  select p_plant, m.t - m.t % 300,
         coalesce(sum(m.dur) filter (where m.all_in), 0)::smallint,
         (sum(greatest(m.grid, 0) * m.dur) filter (where m.all_in) / 3600)::real,
         (sum(greatest(-m.grid, 0) * m.dur) filter (where m.all_in) / 3600)::real,
         coalesce(sum(m.dur) filter (where m.present is not null), 0)::smallint,
         -- one inverter On is On
         coalesce(sum(m.dur) filter (where not m.present), 0)::smallint,
         (min(m.t) filter (where not m.present) - (m.t - m.t % 300))::smallint,
         (max(m.t + m.dur) filter (where not m.present) - (m.t - m.t % 300))::smallint,
         -- the peaks: the highest moment with every inverter known, its first second
         max(m.pv) filter (where m.pv_in), ((array_agg(m.t order by m.pv desc, m.t) filter (where m.pv_in))[1] - (m.t - m.t % 300))::smallint,
         max(m.load) filter (where m.load_in), ((array_agg(m.t order by m.load desc, m.t) filter (where m.load_in))[1] - (m.t - m.t % 300))::smallint,
         max(m.grid) filter (where m.all_in), ((array_agg(m.t order by m.grid desc, m.t) filter (where m.all_in))[1] - (m.t - m.t % 300))::smallint
    from m
   where (m.t - m.t % 300) not in (select ts from held)
   group by m.t - m.t % 300
   order by 2
  on conflict (plant_id, ts) do update set
    covered_s = excluded.covered_s, bought_wh = excluded.bought_wh, sold_wh = excluded.sold_wh,
    voted_s = excluded.voted_s, grid_off_s = excluded.grid_off_s, off_from = excluded.off_from, off_to = excluded.off_to,
    pv_max_w = excluded.pv_max_w, pv_max_s = excluded.pv_max_s, load_max_w = excluded.load_max_w, load_max_s = excluded.load_max_s,
    grid_max_w = excluded.grid_max_w, grid_max_s = excluded.grid_max_s
   where o.ts >= keep or excluded.covered_s > o.covered_s
      or (excluded.covered_s = o.covered_s and excluded.voted_s >= o.voted_s)
      -- the grid of a summed block that gave way here: the inverters' now
      or o.ts in (select ts from bdel)
  returning 1
  ),
  pdel as (
    delete from plants.plant_5m o
     where o.plant_id = p_plant and o.ts >= a and o.ts < b and o.ts >= keep
       and o.ts not in (select distinct m.t - m.t % 300 from m) and o.ts not in (select ts from held)
  ),
  xs0 as (
    -- strings: one sample per upload, its read's (or, with no read that minute, its own time)
    select distinct on (st.sn, st.no, coalesce(l.run, -st.ts)) st.sn, st.no, coalesce(l.s, st.ts) as ts, st.power_w, st.volt_v, st.today_kwh,
           (l.held is null) as settled, st.ts as rts
      from public.strings st
      left join (select lrun.sn, lrun.ts, lrun.run, lrun.held, lr.s from lrun join lr on lr.sn = lrun.sn and lr.run = lrun.run) l
        on l.sn = st.sn and l.ts = st.ts
     where st.plant_id = p_plant and st.ts >= a - 2 * maxcap and st.ts < b + maxcap
     order by st.sn, st.no, coalesce(l.run, -st.ts), (l.held is not null), st.ts
  ),
  xs as (
    -- each upload holds to the next of its string, at most its inverter's usual upload gap; two dated
    -- the same second: the settled, then the later read holds (the other holds nothing)
    select xs0.*, least(coalesce(lead(xs0.ts) over (partition by xs0.sn, xs0.no order by xs0.ts, xs0.settled, xs0.rts), b), xs0.ts + c.lc, b) as e
      from xs0 join cap c on c.sn = xs0.sn
  ),
  sg as (
    select g.blk, x.sn, x.no,
           sum(least(x.e, g.blk + 300) - greatest(x.ts, g.blk))::smallint as covered_s,
           (sum(greatest(x.power_w, 0) * (least(x.e, g.blk + 300) - greatest(x.ts, g.blk))) filter (where x.power_w is not null) / 3600)::real as wh,
           max(x.power_w)::real as max_w, ((array_agg(greatest(x.ts, g.blk) order by x.power_w desc nulls last, x.ts))[1] - g.blk)::smallint as max_s,
           (sum(x.volt_v * (least(x.e, g.blk + 300) - greatest(x.ts, g.blk)))
              / nullif(sum(least(x.e, g.blk + 300) - greatest(x.ts, g.blk)) filter (where x.volt_v is not null), 0))::real as volt_avg,
           -- the block's own counter: one held over from before midnight is yesterday's
           (array_agg(x.today_kwh order by x.ts desc) filter (where x.ts >= g.blk and x.today_kwh is not null))[1]::real as today_kwh
      from xs x
      cross join lateral generate_series(greatest(x.ts, a) - greatest(x.ts, a) % 300, x.e - 1, 300) g(blk)
     where x.e > x.ts and x.e > a
     group by g.blk, x.sn, x.no
  ),
  sins as (
  insert into plants.string_5m as o (plant_id, ts, sn, no, covered_s, wh, max_w, max_s, volt_avg, today_kwh)
  select p_plant, sg.blk, sg.sn, sg.no, sg.covered_s, sg.wh, sg.max_w, sg.max_s, sg.volt_avg, sg.today_kwh
    from sg
   order by 2, 3, 4
  on conflict (plant_id, ts, sn, no) do update set
    covered_s = excluded.covered_s, wh = excluded.wh, max_w = excluded.max_w, max_s = excluded.max_s,
    volt_avg = excluded.volt_avg, today_kwh = coalesce(excluded.today_kwh, o.today_kwh)
   where o.ts >= keep or excluded.covered_s >= o.covered_s
  returning 1
  ),
  sdel as (
    delete from plants.string_5m o
     where o.plant_id = p_plant and o.ts >= a and o.ts < b and o.ts >= keep and o.sn <> ''
       and not exists (select 1 from sg where sg.sn = o.sn and sg.no = o.no and sg.blk = o.ts)
  )
  select count(*) into n from ins;

  return n;
end $function$;;

CREATE OR REPLACE FUNCTION plants.period_figures(p_plant bigint, p_from date, p_to date)
 RETURNS TABLE(pv double precision, load double precision, imp double precision, exp double precision, chg double precision, dischg double precision, f double precision[], n integer)
 LANGUAGE sql
 STABLE
AS $function$
  -- SOLAR-715: the one sum of a plant's days (plants.day_energy), from p_from to p_to. f: the seven
  -- flows (pv_home, pv_batt, pv_grid, batt_home, batt_grid, grid_home, grid_batt); n: days covered.
  -- Taken into the callers' queries, as plants.block_sums is.
  -- SOLAR-790 (audit item 3): a whole calendar month in the span that has the brand's month row and
  -- a day without figures counts its month row instead of its days (no flows: the row has none), so
  -- the app's week to lifetime (plants.now_base) and the emails' spans are one figure.
  with mon as (
    select pe.period as a, (pe.period + interval '1 month')::date as z, pe.pv_kwh as pv, coalesce(pe.load_kwh, 0) as load,
           coalesce(pe.imp_kwh, 0) as imp, coalesce(pe.exp_kwh, 0) as exp, coalesce(pe.chg_kwh, 0) as chg,
           coalesce(pe.dischg_kwh, 0) as dischg
      from public.plant_energy pe
     where pe.plant_id = p_plant and pe.bucket = 'month' and pe.pv_kwh is not null
       and pe.period >= p_from and (pe.period + interval '1 month')::date - 1 <= p_to
       and (select count(*) from plants.day_energy e
             where e.plant_id = p_plant and e.day >= pe.period and e.day < (pe.period + interval '1 month')::date
               and e.pv is not null) < (pe.period + interval '1 month')::date - pe.period),
  dy as (
    select e.* from plants.day_energy e
     where e.plant_id = p_plant and e.day between p_from and p_to
       and not exists (select 1 from mon m where e.day >= m.a and e.day < m.z))
  select coalesce(d.pv, 0) + coalesce(m.pv, 0), coalesce(d.load, 0) + coalesce(m.load, 0),
         coalesce(d.imp, 0) + coalesce(m.imp, 0), coalesce(d.exp, 0) + coalesce(m.exp, 0),
         coalesce(d.chg, 0) + coalesce(m.chg, 0), coalesce(d.dischg, 0) + coalesce(m.dischg, 0),
         d.f, d.n + coalesce(m.n, 0)
    from (select sum(e.pv) as pv, sum(e.load) as load, sum(e.imp) as imp, sum(e.exp) as exp, sum(e.chg) as chg, sum(e.dischg) as dischg,
                 array[coalesce(sum(e.pv_home), 0), coalesce(sum(e.pv_batt), 0), coalesce(sum(e.pv_grid), 0),
                       coalesce(sum(e.batt_home), 0), coalesce(sum(e.batt_grid), 0), coalesce(sum(e.grid_home), 0),
                       coalesce(sum(e.grid_batt), 0)]::double precision[] as f,
                 (count(*) filter (where e.pv is not null))::int as n
            from dy e) d,
         (select sum(x.pv) as pv, sum(x.load) as load, sum(x.imp) as imp, sum(x.exp) as exp, sum(x.chg) as chg,
                 sum(x.dischg) as dischg, sum(x.z - x.a)::int as n
            from mon x) m
$function$;;

CREATE OR REPLACE FUNCTION plants.now_base(p_plant bigint, p_day date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
-- SOLAR-715: what a plant's figures need from the days before p_day, worked out once a day and
-- again when its rows change (v: plants.base_version). plants.now_figures adds today.
--   tot   week, month, year, lifetime: the 6 totals and 7 flows of the finished days, a month at a
--         time through plants.period_figures (a whole month with a day missing counts the brand's
--         month row when there is one). This month counts its day rows.
--   mrow  this month's brand row when no day of this month before today has figures (a fresh
--         link): the month then shows the larger of it and today, as before
--   tr    today's trend's matching day (pa): yesterday. Week, month and year need nothing from here
--         (plants.now_figures, public.period_trends; SOLAR-793)
--   days  the 29 days before p_day: date, 6 totals, 7 flows, measured
declare
  d date := p_day;
  w0 date := date_trunc('week', p_day)::date; m0 date := date_trunc('month', p_day)::date; y0 date := date_trunc('year', p_day)::date;
  mrow double precision[]; since date; tot jsonb; tr jsonb;
begin
  select array[pe.pv_kwh, coalesce(pe.load_kwh, 0), coalesce(pe.imp_kwh, 0), coalesce(pe.exp_kwh, 0),
               coalesce(pe.chg_kwh, 0), coalesce(pe.dischg_kwh, 0)] into mrow
    from public.plant_energy pe where pe.plant_id = p_plant and pe.bucket = 'month' and pe.period = m0 and pe.pv_kwh is not null
     and not exists (select 1 from plants.day_energy e where e.plant_id = p_plant and e.day >= m0 and e.day < d and e.pv is not null);

  -- one row for this week and one a month, their 13 figures in x; then each period's sum of them
  with spans as (
    select w0 as a, d as z, true as wk
    union all
    select m.a, least((m.a + interval '1 month')::date, d), false
      from (select m0 as a
            union select date_trunc('month', e.day)::date from plants.day_energy e where e.plant_id = p_plant and e.day < m0
            union select pe.period from public.plant_energy pe where pe.plant_id = p_plant and pe.bucket = 'month' and pe.period < m0 and pe.pv_kwh is not null) m),
  rows as materialized (
    select s.a, s.wk, array[f.pv, f.load, f.imp, f.exp, f.chg, f.dischg] || f.f as x
      from spans s
      cross join lateral plants.period_figures(p_plant, s.a, s.z - 1) f)
  select (select jsonb_object_agg(q.k, q.s) from (
            select p.k, (select jsonb_agg(u.v order by u.i) from (
                     select i, sum(r.x[i]) as v from rows r, generate_series(1, 13) i where r.wk = (p.k = 'week') and r.a >= p.a group by i) u) as s
              from (values ('week', w0), ('month', m0), ('year', y0), ('lifetime', '-infinity'::date)) p(k, a)) q),
         least((select min(r.a) from rows r where not r.wk and r.a < m0 and r.x[1] > 0),
               (select min(e.day) from plants.day_energy e where e.plant_id = p_plant and e.day >= m0 and e.day < d and e.pv > 0))
    into tot, since;

  -- D4: today's matching day
  tr := jsonb_build_object('today', jsonb_build_object('pa', d - 1));

  return jsonb_build_object('day', d, 'v', plants.base_version(p_plant), 'since', since, 'mrow', to_jsonb(mrow),
    'tot', tot,
    'tr', tr,
    'days', coalesce((select jsonb_agg(jsonb_build_array(e.day,
              round(e.pv::numeric, 4), round(e.load::numeric, 4), round(e.imp::numeric, 4), round(e.exp::numeric, 4),
              round(e.chg::numeric, 4), round(e.dischg::numeric, 4),
              round(e.pv_home::numeric, 4), round(e.pv_batt::numeric, 4), round(e.pv_grid::numeric, 4),
              round(e.batt_home::numeric, 4), round(e.batt_grid::numeric, 4), round(e.grid_home::numeric, 4),
              round(e.grid_batt::numeric, 4), e.measured::int) order by e.day)
                        from plants.day_energy e
                       where e.plant_id = p_plant and e.day between d - 29 and d - 1 and e.pv is not null), '[]'::jsonb));
end $function$;;

CREATE OR REPLACE FUNCTION plants.slice_energy(p_plant bigint, p_lo bigint, p_cut bigint, OUT pv double precision, OUT load double precision, OUT imp double precision)
 RETURNS record
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  -- the slice p_lo to p_cut's minute (with it) from the 5-minute blocks (SOLAR-790), kWh: the block
  -- the slice ends in counts for the part of it up to that minute's end. plpgsql: the plan is kept
  -- between calls (SOLAR-746)
  select coalesce(sum(b.pv * b.fr), 0) / 1000, coalesce(sum(b.load * b.fr), 0) / 1000, coalesce(sum(b.imp * b.fr), 0) / 1000
    into pv, load, imp
    from (select x.pv, x.load, x.imp, least(1.0, (p_cut - p_cut % 60 + 60 - x.ts) / 300.0)::double precision as fr
            from (select k.ts, k.pv_wh::float8 as pv, k.load_wh::float8 as load, null::float8 as imp
                    from plants.block_rows(p_plant, p_lo, p_cut + 1) k
                  union all
                  select g.ts, null, null, g.bought_wh
                    from plants.plant_5m g where g.plant_id = p_plant and g.ts >= p_lo and g.ts <= p_cut) x) b;
end $function$;;

CREATE OR REPLACE FUNCTION plants.slice_coverage(p_plant bigint, p_lo bigint, p_cut bigint)
 RETURNS TABLE(sn text, n double precision)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
#variable_conflict use_column
begin
  -- each inverter's minutes in the slice p_lo to p_cut's minute (with it), from the 5-minute blocks'
  -- covered seconds (SOLAR-790); the block the slice ends in counts for the part of it up to that
  -- minute's end. A day stored only summed (sn = ''): every inverter has its covered seconds
  return query
  with c as (
    select k.sn, sum(k.covered_s * least(1.0, (p_cut - p_cut % 60 + 60 - k.ts) / 300.0)) / 60.0 as n
      from plants.block_rows(p_plant, p_lo, p_cut + 1) k
     group by k.sn)
  select i.sn, (coalesce((select c.n from c where c.sn = i.sn), 0) + coalesce((select c.n from c where c.sn = ''), 0))::double precision
    from plants.inverter_info i where i.plant_id = p_plant;
end $function$;;

CREATE OR REPLACE FUNCTION plants.day_flows_raw(p_plant bigint, p_day date)
 RETURNS double precision[]
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  lo bigint := public.day_start_epoch_tz(p_day, plants.tz(p_plant));
  hi bigint := public.day_start_epoch_tz(p_day + 1, plants.tz(p_plant));
begin
  -- the day's flows, split per 5-minute block (SOLAR-790: the blocks; each inverter's battery in and
  -- out kept apart, the plant's net grid). kWh. null: no blocks that day (plpgsql: the plan is kept
  -- between calls)
  return (select case when count(*) > 0 then array[coalesce(sum(f.pv_home), 0), coalesce(sum(f.pv_batt), 0), coalesce(sum(f.pv_grid), 0),
               coalesce(sum(f.batt_home), 0), coalesce(sum(f.batt_grid), 0), coalesce(sum(f.grid_home), 0),
               coalesce(sum(f.grid_batt), 0)]::double precision[] end
    from (select q.ts, sum(q.pv) as pv, sum(q.load) as load, sum(q.chg) as chg, sum(q.dis) as dis, sum(q.imp) as imp, sum(q.exp) as exp
            from (select b.ts, b.pv_wh as pv, b.load_wh as load, b.chg_wh as chg, b.dis_wh as dis, null::real as imp, null::real as exp
                    from plants.block_rows(p_plant, lo, hi) b where b.covered_s > 0
                  union all
                  select g.ts, null, null, null, null, g.bought_wh, g.sold_wh
                    from plants.plant_5m g where g.plant_id = p_plant and g.ts >= lo and g.ts < hi and g.covered_s > 0) q
           group by q.ts) s
    cross join lateral (select greatest(0, coalesce(s.pv, 0)) / 1000.0 as pv, greatest(0, coalesce(s.load, 0)) / 1000.0 as load,
                               greatest(0, coalesce(s.chg, 0)) / 1000.0 as chg, greatest(0, coalesce(s.dis, 0)) / 1000.0 as dis,
                               greatest(0, coalesce(s.imp, 0)) / 1000.0 as imp, greatest(0, coalesce(s.exp, 0)) / 1000.0 as exp) v
    cross join lateral (select least(v.pv, v.load) as ph) a
    cross join lateral (select least(v.pv - a.ph, v.chg) as pb, least(v.load - a.ph, v.dis) as bh) b
    cross join lateral (select least(v.load - a.ph - b.bh, v.imp) as gh, least(v.pv - a.ph - b.pb, v.exp) as pg) c
    cross join lateral (select a.ph as pv_home, b.pb as pv_batt, c.pg as pv_grid,
                               b.bh as batt_home, greatest(0, least(v.dis - b.bh, v.exp - c.pg)) as batt_grid,
                               c.gh as grid_home, greatest(0, least(v.imp - c.gh, v.chg - b.pb)) as grid_batt) f);
end $function$;;

CREATE OR REPLACE FUNCTION plants.day_figures(p_plant bigint, p_day date)
 RETURNS plants.day_energy
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  r plants.day_energy;
  b public.plant_energy;
  h record;
  f double precision[];
  tz text := plants.tz(p_plant);
begin
  r.plant_id := p_plant; r.day := p_day; r.built_at := now();
  -- the battery sign decision the minutes below were saved under, read before them: a decision
  -- that commits while they are read leaves a stamp that differs, and the day is built again (SOLAR-737)
  r.sign_at := (select pc.batt_sign_updated_at from public.plant_config pc where pc.plant_id = p_plant);
  r.src_refill := (select max(x.closed_at) from history.days x where x.plant = p_plant and x.day = p_day and x.kind = 'minutes' and x.status <> 'queued');
  -- the brand's finished day row (synced after the day ended); else the day's 5-minute blocks
  -- (SOLAR-790: kept for good, so no longer only within the fortnight)
  select * into b from public.plant_energy pe where pe.plant_id = p_plant and pe.bucket = 'day' and pe.period = p_day and pe.pv_kwh is not null;
  r.src_synced := b.synced_at;
  r.final := plants.day_final(b.synced_at, to_timestamp(public.day_start_epoch_tz(p_day + 1, tz)));
  if r.final then
    r.pv := b.pv_kwh; r.load := b.load_kwh; r.imp := b.imp_kwh; r.exp := b.exp_kwh; r.chg := b.chg_kwh; r.dischg := b.dischg_kwh;
  else
    select s.pv::numeric / 60000.0, s.load::numeric / 60000.0, s.imp::numeric / 60000.0,
           s.exp::numeric / 60000.0, s.chg::numeric / 60000.0, s.dischg::numeric / 60000.0
      into r.pv, r.load, r.imp, r.exp, r.chg, r.dischg
      from plants.block_sums(p_plant, public.day_start_epoch_tz(p_day, tz), public.day_start_epoch_tz(p_day + 1, tz)) s;
  end if;
  select * into h from plants.day_has(p_plant);
  r.has_batt := h.batt; r.has_grid := h.grid;
  f := plants.day_flows_raw(p_plant, p_day);
  r.measured := f is not null;
  f := plants.day_split(f, array[r.pv, r.load, r.imp, r.exp, r.chg, r.dischg], h.batt, h.grid);
  r.pv_home := f[1]; r.pv_batt := f[2]; r.pv_grid := f[3]; r.batt_home := f[4]; r.batt_grid := f[5];
  r.grid_home := f[6]; r.grid_batt := f[7];
  r.independence := (plants.day_ratios(r.load, r.imp, null)).independence;
  return r;
end $function$;;

CREATE OR REPLACE FUNCTION plants.day_check(p_plant bigint, p_day date)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
-- SOLAR-790: one plant-day of blocks judged against the inverters' own counters. Per inverter: solar,
-- home, battery in and out (the plant's battery sign says which raw side is which), counters as the
-- lifetime counter's rise over the day (not judged when the day before has no counter). Per plant:
-- grid bought and sold against the import and export counters times the grid scale, and the balance
-- (solar + bought + battery out less home + sold + battery in: the losses, ours against the
-- counters', 5% of what came in). A figure is flagged when it is off
-- by over 5% and over 0.3 kWh (a small figure's percent says nothing). Counters are read at each
-- inverter's last block with counters in the half hour before each midnight, and the blocks summed
-- are the ones after the first of those, to the second and with it. Grid per inverter is not
-- judged: an inverter's grid watts are its own current, its counter the plant's meter. Only days
-- each figure's blocks cover at least 95% (the balance: its least covered part) are judged (a hole is the history refill's job, and a plant's link
-- day starts mid-day); the rest are kept, unflagged, with what they cover. Fake plants (brand mock)
-- are not checked: their counters never move. A logger that uploads about every 5 minutes (its
-- usual gap, private.hold_s, 300 s or more) has its battery judged over the 7 days to p_day:
-- one reading per 5 minutes stands for 5 minutes while battery power swings each minute, so a day
-- runs up to ~6% either side of the counter while a week sums within ~2%. Returns the figures flagged. The plant's admin alarm ('reading:<plant>') follows its newest checked day.
declare
  tz text := plants.tz(p_plant);
  d0 bigint := public.day_start_epoch_tz(p_day, plants.tz(p_plant));
  d1 bigint := public.day_start_epoch_tz(p_day + 1, plants.tz(p_plant));
  d7 bigint := public.day_start_epoch_tz(p_day - 6, plants.tz(p_plant));
  pos_out boolean := coalesce((select s.batt_positive_means from plants.settings s where s.plant_id = p_plant), 'discharging') = 'discharging';
  scale double precision := public.q_grid_feed_scale(p_plant);
  n int;
begin
  if (select i.brand from plants.plant_info i where i.id = p_plant) = 'mock' then return 0; end if;
  delete from plants.day_checks where plant_id = p_plant and day = p_day;
  with slow as (select u.sn from private.hold_s(p_plant, d1, 'live') u where u.hold_s >= 300),
  -- each inverter's boundary blocks: the last with counters in the half hour before each midnight
  -- (a counter read long before midnight would leave energy out). Its counters are those of its last
  -- live read, so the blocks after one boundary, to the other's and with it, are what they count
  bk as (
    select k.sn, k.ts, case when k.ts < d7 then 7 when k.ts < d0 then 0 else 1 end as side,
           k.pv_total, k.load_total, k.batt_chg_total, k.batt_dis_total, k.grid_in_total, k.grid_out_total
      from plants.inverter_5m k
     where k.plant_id = p_plant and k.sn <> ''
       and (k.ts >= d7 - 1800 and k.ts < d7 or k.ts >= d0 - 1800 and k.ts < d0 or k.ts >= d1 - 1800 and k.ts < d1)
       and coalesce(k.pv_total, k.load_total, k.batt_chg_total, k.batt_dis_total, k.grid_in_total, k.grid_out_total) is not null
  ),
  -- a boundary block has every counter the inverter reads in that half hour
  bd as (
    select bk.sn,
           max(bk.ts) filter (where bk.side = 7 and ok) as t7,
           max(bk.ts) filter (where bk.side = 0 and ok) as t0,
           max(bk.ts) filter (where bk.side = 1 and ok) as t1
      from bk
      join (select sn, side, bool_or(pv_total is not null) as h1, bool_or(load_total is not null) as h2,
                   bool_or(batt_chg_total is not null) as h3, bool_or(batt_dis_total is not null) as h4,
                   bool_or(grid_in_total is not null) as h5, bool_or(grid_out_total is not null) as h6
              from bk group by sn, side) h using (sn, side)
     cross join lateral (select (bk.pv_total is not null or not h.h1) and (bk.load_total is not null or not h.h2)
                                and (bk.batt_chg_total is not null or not h.h3) and (bk.batt_dis_total is not null or not h.h4)
                                and (bk.grid_in_total is not null or not h.h5) and (bk.grid_out_total is not null or not h.h6) as ok) o
     group by bk.sn
  ),
  -- what the blocks count between the boundaries (no boundary: the day's own blocks), and how much of
  -- it each figure covers (a figure only counts the blocks it has watts in)
  b as (
    select x.sn, x.pv, x.load, x.batt_in, x.batt_out, x.gin, x.gout,
           x.c_pv / x.span as c_pv, x.c_load / x.span as c_load, x.c_batt / x.span as c_batt, x.c_grid / x.span as c_grid
      from (select k.sn, (max(w.hi) - max(w.lo))::real as span,
                   sum(k.pv_wh) / 1000 as pv, sum(k.load_wh) / 1000 as load,
                   sum(case when pos_out then k.batt_neg_wh else k.batt_pos_wh end) / 1000 as batt_in,
                   sum(case when pos_out then k.batt_pos_wh else k.batt_neg_wh end) / 1000 as batt_out,
                   sum(k.grid_pos_wh) / 1000 as gin, sum(k.grid_neg_wh) / 1000 as gout,
                   sum(k.covered_s) filter (where k.pv_wh is not null) as c_pv,
                   sum(k.covered_s) filter (where k.load_wh is not null) as c_load,
                   sum(k.covered_s) filter (where k.batt_pos_wh is not null) as c_batt,
                   sum(k.covered_s) filter (where k.grid_pos_wh is not null) as c_grid
              from (select s.sn, coalesce(bd.t0, d0 - 300) as lo, coalesce(bd.t1, d1 - 300) as hi
                      from (select distinct sn from plants.inverter_5m where plant_id = p_plant and ts >= d0 and ts < d1 and sn <> '') s
                      left join bd on bd.sn = s.sn) w
              join plants.inverter_5m k on k.plant_id = p_plant and k.sn = w.sn and k.ts > w.lo and k.ts <= w.hi
             group by k.sn) x
  ),
  -- the counters at the boundary blocks
  c as (
    select bd.sn, k0.pv_total as pv0, k1.pv_total as pv1, k0.load_total as ld0, k1.load_total as ld1,
           k0.batt_chg_total as ch0, k1.batt_chg_total as ch1, k0.batt_dis_total as ds0, k1.batt_dis_total as ds1,
           k0.grid_in_total as gi0, k1.grid_in_total as gi1, k0.grid_out_total as go0, k1.grid_out_total as go1
      from bd
      join plants.inverter_5m k0 on k0.plant_id = p_plant and k0.sn = bd.sn and k0.ts = bd.t0
      join plants.inverter_5m k1 on k1.plant_id = p_plant and k1.sn = bd.sn and k1.ts = bd.t1
  ),
  t as (
    select c.sn,
           case when c.pv1 >= c.pv0 then c.pv1 - c.pv0 end as pv, case when c.ld1 >= c.ld0 then c.ld1 - c.ld0 end as load,
           case when c.ch1 >= c.ch0 then c.ch1 - c.ch0 end as batt_in, case when c.ds1 >= c.ds0 then c.ds1 - c.ds0 end as batt_out,
           case when c.gi1 >= c.gi0 then c.gi1 - c.gi0 end as gin, case when c.go1 >= c.go0 then c.go1 - c.go0 end as gout
      from c
  ),
  -- a 5-minute logger's battery: the 7 days to p_day, the lifetime counters' rise between the
  -- boundary blocks; a counter that went back anywhere in the window (a reset) says nothing
  w7 as (
    select k.sn, k.ts, k.batt_pos_wh, k.batt_neg_wh, k.covered_s, k.batt_chg_total, k.batt_dis_total,
           k.ts = bd.t7 as first, k.ts = bd.t1 as last, (bd.t1 - bd.t7)::real as span,
           k.batt_chg_total < max(k.batt_chg_total) over (partition by k.sn order by k.ts rows between unbounded preceding and 1 preceding)
             or k.batt_dis_total < max(k.batt_dis_total) over (partition by k.sn order by k.ts rows between unbounded preceding and 1 preceding) as back
      from bd join plants.inverter_5m k on k.plant_id = p_plant and k.sn = bd.sn and k.ts >= bd.t7 and k.ts <= bd.t1
     where bd.sn in (select sn from slow)
  ),
  b7 as (
    select sn, sum(covered_s) filter (where batt_pos_wh is not null and not first) / max(span) as covered,
           sum(case when pos_out then batt_neg_wh else batt_pos_wh end) filter (where not first) / 1000 as batt_in,
           sum(case when pos_out then batt_pos_wh else batt_neg_wh end) filter (where not first) / 1000 as batt_out
      from w7 group by sn
  ),
  t7 as (
    select sn, max(batt_chg_total) filter (where last) - max(batt_chg_total) filter (where first) as batt_in,
           max(batt_dis_total) filter (where last) - max(batt_dis_total) filter (where first) as batt_out
      from w7 group by sn
    having not coalesce(bool_or(back), false)
  ),
  inv as (
    select b.sn, f.figure, f.ours, f.theirs, coalesce(f.covered, 0) as covered, 1 as days
      from b join t on t.sn = b.sn
     cross join lateral (values ('pv', b.pv, t.pv, b.c_pv), ('load', b.load, t.load, b.c_load),
                                ('batt_in', b.batt_in, t.batt_in, b.c_batt), ('batt_out', b.batt_out, t.batt_out, b.c_batt)) f(figure, ours, theirs, covered)
     where f.theirs is not null
       and not (f.figure like 'batt%' and b.sn in (select sn from slow))
    union all
    select b7.sn, f.figure, f.ours, f.theirs, coalesce(b7.covered, 0) as covered, 7
      from b7 join t7 on t7.sn = b7.sn
     cross join lateral (values ('batt_in', b7.batt_in, t7.batt_in), ('batt_out', b7.batt_out, t7.batt_out)) f(figure, ours, theirs)
     where f.theirs >= 0   -- a counter that went back (a reset) says nothing
  ),
  -- the plant's grid between the inverters' boundary blocks when they share them (else the day's
  -- blocks, and the plant's figures are not covered: counters and blocks would span different times)
  pw as (
    select case when x.same then x.lo else d0 - 300 end as lo, case when x.same then x.hi else d1 - 300 end as hi, x.same
      from (select coalesce(count(distinct bd.t0) = 1 and count(distinct bd.t1) = 1 and count(*) = count(bd.t0) and count(*) = count(bd.t1), false) as same,
                   min(bd.t0) as lo, min(bd.t1) as hi
              from b left join bd using (sn)) x
  ),
  p as (
    -- a day with a block stored summed: its grid is the brand's plant sum, not the inverters', and
    -- the counters span it too: the plant's figures are not judged (SOLAR-790)
    select case when bool_and(pw.same) and not exists (select 1 from plants.inverter_5m s where s.plant_id = p_plant and s.sn = ''
                                                          and s.ts > max(pw.lo) and s.ts <= max(pw.hi))
                then sum(k.covered_s) / (max(pw.hi) - max(pw.lo))::real else 0 end as covered,
           sum(k.bought_wh) / 1000 as bought, sum(k.sold_wh) / 1000 as sold
      from pw join plants.plant_5m k on k.plant_id = p_plant and k.ts > pw.lo and k.ts <= pw.hi
  ),
  pl as (
    -- the balance counts on the least covered of what it sums
    select '' as sn, f.figure, f.ours, f.theirs,
           case when f.figure = 'balance' then least(p.covered, (select min(least(
             -- a counter that moved with none of its watts read: none of it covered
             case when t.pv > 0 then coalesce(b.c_pv, 0) else b.c_pv end,
             case when t.load > 0 then coalesce(b.c_load, 0) else b.c_load end,
             case when coalesce(t.batt_in, 0) + coalesce(t.batt_out, 0) > 0 then coalesce(b.c_batt, 0) else b.c_batt end))
             from b left join t using (sn))) else p.covered end as covered,
           1 as days
      from p cross join lateral (values
        ('bought', p.bought, (select sum(gin) * scale from t having count(gin) > 0)),
        ('sold', p.sold, (select sum(gout) * scale from t having count(gout) > 0)),
        -- what went in less what came out: the inverters' losses, ours against the counters'
        ('balance', (select sum(pv) + sum(batt_out) - sum(load) - sum(batt_in) from b) + p.bought - p.sold,
                    (select sum(pv) + sum(batt_out) - sum(load) - sum(batt_in) + (sum(gin) - sum(gout)) * scale from t))) f(figure, ours, theirs)
     where p.covered > 0 and f.theirs is not null and f.ours is not null
       -- every inverter with blocks has its counters, or the plant's figures would compare all of
       -- ours with part of theirs
       and (select count(*) from b) = (select count(*) from t join b using (sn)
                                        where t.pv is not null and t.load is not null and t.batt_in is not null
                                          and t.batt_out is not null and t.gin is not null and t.gout is not null)
  )
  insert into plants.day_checks (plant_id, day, sn, figure, ours, theirs, covered, days, flagged)
  select p_plant, p_day, x.sn, x.figure, round(x.ours::numeric, 2), round(x.theirs::numeric, 2), round(x.covered::numeric, 3), x.days,
         -- a figure ours cannot measure (no battery watts) is kept, never flagged
         coalesce(x.covered >= 0.95 and abs(x.ours - x.theirs) > greatest(0.05 * case when x.figure = 'balance' then x.base else abs(x.theirs) end, 0.3), false)
    from (select inv.*, null::double precision as base from inv
          union all
          -- the balance's 5% is of everything that came in by the counters
          select pl.*, (select sum(pv) + sum(batt_out) + coalesce(sum(gin), 0) * scale from t) from pl) x;
  -- the spans against the evidence (SOLAR-790): an inverter's blocks with time covered outside
  -- every span of its own mean a writer missed it (plants.block_inverters would leave it out)
  insert into plants.day_checks (plant_id, day, sn, figure, ours, theirs, covered, days, flagged)
  select p_plant, p_day, k.sn, 'spans', count(*), 0, null, 1, true
    from plants.inverter_5m k
   where k.plant_id = p_plant and k.sn <> '' and k.covered_s > 0 and k.ts >= d0 and k.ts < d1
     and not exists (select 1 from plants.inverter_spans s
                      where s.plant_id = p_plant and s.sn = k.sn and s.from_ts <= k.ts
                        and k.ts <= s.last_ts + 2 * 86400)
   group by k.sn;
  select count(*) into n from plants.day_checks where plant_id = p_plant and day = p_day and flagged;
  -- the admin alarm follows the newest day checked; a plant that never failed gets no row
  if not exists (select 1 from plants.day_checks where plant_id = p_plant and day > p_day)
     and (n > 0 or exists (select 1 from private.job_checks c where c.name = 'reading:' || p_plant)) then
    perform public.job_check_save(jsonb_build_array(jsonb_build_object(
      'name', 'reading:' || p_plant, 'failing', n > 0,
      'detail', (select jsonb_build_object('day', p_day) || coalesce(jsonb_object_agg(coalesce(nullif(d.sn, '') || ' ', '') || d.figure
                          || case when d.days > 1 then ' (' || d.days || ' days)' else '' end,
                          d.ours || ' vs ' || d.theirs), '{}')
                   from plants.day_checks d where d.plant_id = p_plant and d.day = p_day and d.flagged))));
  end if;
  return n;
end $function$;;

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
$function$;;

CREATE OR REPLACE FUNCTION plants.now_figures(p_plant bigint, p_at timestamp with time zone, p_base jsonb, p_today jsonb, p_trends jsonb, p_raw double precision[], p_life double precision[] DEFAULT NULL::double precision[])
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
-- SOLAR-715: every energy figure a plant shows, from one place. The finished days come from
-- plants.now_base (p_base, whose day is the answer's), today from plants.now_build's minute sums
-- (p_today: answer.today; p_raw: its pv, load, imp unrounded, for today's trend, as the matching slice is).
-- Saved and independence: plants.day_ratios only, from the kWh as shown (SOLAR-729).
--   today, week, month, year, lifetime  pv, load, imp, exp, chg, dischg, flows, saved, independence,
--           trend (D4 below; null when none was worked out). The one set every screen reads (SOLAR-795).
--           today is null before the day's first reading.
--   lifetime  each of the 6 totals is the inverters' own lifetime counter (p_life,
--           plants.inverter_counters, since each was installed) where every inverter has one, else
--           the day and month rows; saved and independence from those (SOLAR-795). counted: the
--           totals from the counters. Its flows stay the rows they split (SOLAR-789)
--   days    the last 30 days, today last: [date, 6 totals, 7 flows, measured]
--   trends  D4 (p_trends: week, month and year worked out before, kept between 5-minute ticks;
--           today's at every build, SOLAR-810). kWh in place of
--           % at 200% or more.
--           today: so far today against yesterday up to the same plant minute; shown only when
--           yesterday has 90% of its minutes up to now (from its 5th) from every inverter; else none.
--           week, month, year: whole finished days only, both sides (SOLAR-793): this period to
--           yesterday against the one before to yesterday a week, a month, a year back (to), from
--           public.period_trends as the emails: shown only when every one of those days has
--           figures; else none. The period's first day has no finished day: none, why 'first-day'.
declare
  tz text := plants.tz(p_plant);
  now_s bigint := extract(epoch from p_at)::bigint;
  d date := p_base->>'day';
  lo bigint := public.day_start_epoch_tz(d, tz);
  rate double precision := (select c.tariff_import from public.plant_config c where c.plant_id = p_plant);
  b jsonb := p_base;
  t jsonb := p_today;
  td double precision[];
  x double precision[];
  k text; e jsonb; pa date; pz date; a_lo bigint; a_cut bigint; w int; ok boolean;
  mat record; r record;
  cur double precision[]; prv double precision[];
  trs jsonb := '{}'::jsonb;
  out jsonb;
begin
  if jsonb_typeof(t) = 'object' then
    td := array[(t->>'pv')::float8, (t->>'load')::float8, (t->>'imp')::float8, (t->>'exp')::float8,
                (t->>'chg')::float8, (t->>'dischg')::float8,
                (t->'flows'->>'pvHome')::float8, (t->'flows'->>'pvBatt')::float8, (t->'flows'->>'pvGrid')::float8,
                (t->'flows'->>'battHome')::float8, (t->'flows'->>'battGrid')::float8,
                (t->'flows'->>'gridHome')::float8, (t->'flows'->>'gridBatt')::float8];
  else
    t := null;
  end if;

  -- D4: week, month and year are kept between 5-minute ticks (p_trends); today's is worked out at
  -- every build, from the today it is given, so the badge compares the figure the tile shows (SOLAR-810)
  trs := coalesce(p_trends - 'today', '{}'::jsonb);
  foreach k in array case when p_trends is not null then array['today'] else array['today', 'week', 'month', 'year'] end loop
      e := b->'tr'->k;
      -- SOLAR-793: week, month, year compare whole finished days only, both sides: this period to
      -- yesterday against the one before to yesterday a week, a month, a year back (pz; on a day the
      -- month or year before lacks, its last day: on 31 Mar, to 28 or 29 Feb); today's slice never
      -- counts. public.period_trends, as the emails: none unless every one of those days has
      -- figures. to: pz, for the card's (?). The first day has no finished day yet
      if k <> 'today' then
        pz := (d - 1 - case k when 'week' then interval '7 days' when 'month' then interval '1 month' else interval '1 year' end)::date;
        if date_trunc(k, d)::date = d then
          trs := trs || jsonb_build_object(k, jsonb_build_object('none', true, 'why', 'first-day'));
        else
          e := public.period_trends(p_plant, date_trunc(k, d)::date, d - 1, date_trunc(k, pz)::date, pz);
          trs := trs || jsonb_build_object(k, case when e is null then jsonb_build_object('none', true)
                                                    else jsonb_build_object('to', pz) || e end);
        end if;
        continue;
      end if;
      pa := (e->>'pa')::date;
      if pa is null then trs := trs || jsonb_build_object(k, jsonb_build_object('none', true)); continue; end if;
      a_lo := public.day_start_epoch_tz(pa, tz);
      -- today: so far against yesterday up to the same plant minute, never past yesterday's end (a
      -- day 23 h long at a clock change)
      a_cut := least(a_lo + (now_s - lo), public.day_start_epoch_tz(pa + 1, tz) - 1);
      w := ((a_cut - a_lo) / 60)::int + 1;
      -- coverage of yesterday so far: every known inverter's minutes plus the brand's refilled ones,
      -- from the minute rows or, where they are gone (kept 31 days), the five-minute rows (SOLAR-708).
      -- Counted from the day's 5th minute: a 5-minute logger's first upload of a day lands at ~00:04,
      -- so a day filled from history may start there (SOLAR-789)
      -- and never an empty slice (in the first minutes the 90% asks for nothing): today against 0 (Sol)
      select coalesce(bool_and(c.n > 0 and c.n >= 0.9 * greatest(w - 5, 0)), false)
        into ok from plants.slice_coverage(p_plant, a_lo, a_cut) c;
      if not ok then trs := trs || jsonb_build_object(k, jsonb_build_object('none', true)); continue; end if;
      select * into mat from plants.slice_energy(p_plant, a_lo, a_cut);
      cur := array[coalesce(p_raw[1], td[1], 0), coalesce(p_raw[2], td[2], 0), coalesce(p_raw[3], td[3], 0)];
      -- to 0.01, as today's (now_build) is, so two equal slices compare equal (SOLAR-794)
      prv := array[round(mat.pv::numeric, 2), round(mat.load::numeric, 2), round(mat.imp::numeric, 2)]::float8[];
      -- cut: where the matching slice ends (epoch s), for the card's (?): elapsed time from midnight,
      -- so at a clock change it is not the same clock time (SOLAR-713)
      trs := trs || jsonb_build_object(k, jsonb_build_object('cut', a_cut) || plants.figure_trends(cur, prv, rate));
  end loop;

  -- today as now_build has it; each period its finished days plus today. A month with no day rows
  -- yet (a fresh link) counts the larger of the brand's month row and today (mrow)
  -- trends: week, month and year kept by now_build between 5-minute ticks (its p_trends), today's
  -- fresh; the answer carries each in its period
  out := jsonb_build_object('today', case when t is not null then t || jsonb_build_object('trend', trs->'today') end,
                            'trends', trs, 'since', b->'since');
  foreach k in array array['week', 'month', 'year', 'lifetime'] loop
    x := array(select (b->'tot'->k->>(i - 1))::float8
                      + case when k <> 'week' and i <= 6 and b->'mrow' <> 'null'
                             then greatest((b->'mrow'->>(i - 1))::float8, coalesce(td[i], 0)) else coalesce(td[i], 0) end
                 from generate_series(1, 13) i);
    if k = 'lifetime' and p_life is not null then
      x := array(select coalesce(case when i <= 6 then p_life[i] end, x[i]) from generate_series(1, 13) i);
    end if;
    select * into r from plants.day_ratios(x[2], x[3], rate);
    out := out || jsonb_build_object(k, jsonb_build_object(
      'pv', round(x[1]::numeric, 4), 'load', round(x[2]::numeric, 4), 'imp', round(x[3]::numeric, 4),
      'exp', round(x[4]::numeric, 4), 'chg', round(x[5]::numeric, 4), 'dischg', round(x[6]::numeric, 4),
      'saved', round(r.saved::numeric, 4), 'independence', round(r.independence::numeric, 4),
      'flows', jsonb_build_object(
        'pvHome', round(x[7]::numeric, 4), 'pvBatt', round(x[8]::numeric, 4), 'pvGrid', round(x[9]::numeric, 4),
        'battHome', round(x[10]::numeric, 4), 'battGrid', round(x[11]::numeric, 4),
        'gridHome', round(x[12]::numeric, 4), 'gridBatt', round(x[13]::numeric, 4)),
      'trend', trs->k));
  end loop;
  out := jsonb_set(out, '{lifetime,counted}', coalesce((select jsonb_agg(f.k order by f.i)
    from unnest(array['pv', 'load', 'imp', 'exp', 'chg', 'dischg']) with ordinality f(k, i) where p_life[f.i] is not null), '[]'::jsonb));
  -- the 30 days' bars: the 29 before and today (0 before its first reading, as Power flow's Today)
  out := out || jsonb_build_object('days', (b->'days') || jsonb_build_array(
    jsonb_build_array(d) || coalesce((select jsonb_agg(round(coalesce(td[i], 0)::numeric, 4) order by i) from generate_series(1, 13) i), '[]'::jsonb)
    || jsonb_build_array((t is not null)::int)));
  return out;
end $function$;;

CREATE OR REPLACE FUNCTION plants.now_build(p_plant bigint, p_old plants.now, p_at timestamp with time zone DEFAULT now(), p_full boolean DEFAULT false, p_trends boolean DEFAULT true, p_day date DEFAULT NULL::date)
 RETURNS plants.now
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  o plants.now := p_old;
  n plants.now;
  c public.plant_config;
  tz text := plants.tz(p_plant);
  now_s bigint := extract(epoch from p_at)::bigint;
  d date := coalesce(p_day, (p_at at time zone tz)::date);   -- plants.now_save's; worked out for a build outside a save
  lo bigint := public.day_start_epoch_tz(d, tz);
  nxt bigint := public.day_start_epoch_tz(d + 1, tz);
  due bigint := nxt;
  last_ts bigint;
  inv record;
  invs jsonb := '{}'::jsonb;
  n_inv int := 0; n_late int := 0; n_off int := 0;
  st text; rh int; age bigint; holds jsonb;
  status text; reason text; login text;
  words text[]; n_links int; all_gone boolean; last_try timestamptz;
  g_ts bigint; g_on boolean; g_now text; kind text; uses boolean; ask boolean := false; since bigint;
  batt jsonb; to_empty int; to_full int; fresh bigint;
  live jsonb; l_ts bigint; l_w double precision; l_soc double precision; l_sign int;
  g_lo bigint; g3_lo bigint; offs bigint[];
  t record; ic record; today jsonb; kept jsonb; cut bigint; newday boolean; again boolean;
  m record;
  fl double precision[];
  fetching boolean; gaps jsonb;
  -- the plant's own second of each 5 minutes for the trends and flows, so the plants' 5-minute
  -- work spreads over the 5 minutes (SOLAR-715)
  slot bigint := ((now_s - p_plant % 300) / 300) * 300 + p_plant % 300;
  tick boolean;
  fig jsonb;
  sgn text;
begin
  select * into c from public.plant_config x where x.plant_id = p_plant;
  -- the battery sign decision, read before the minutes: kept sums and flows of another decision
  -- (it may have turned the minutes round) are summed again (SOLAR-737)
  sgn := extract(epoch from c.batt_sign_updated_at)::text;
  n.plant := p_plant;
  n.built_at := p_at;
  -- the newest saved minute (SOLAR-790: the readings; the minute rows go): in the last 2 days, from
  -- the (plant_id, ts) index's top (between and the order by on purpose, as plants.has_reading);
  -- none there: the last answer's, else the newest block's (readings are kept ~8 days, blocks for good)
  select r.ts into last_ts from public.readings r
   where r.plant_id between p_plant and p_plant and r.ts > now_s - 2 * 86400 and r.ts <= now_s
   order by r.plant_id, r.ts desc limit 1;
  last_ts := coalesce(last_ts, case when (o.answer->>'lastTs')::bigint <= now_s then (o.answer->>'lastTs')::bigint end,
                      (select max(k.ts) from plants.inverter_5m k where k.plant_id = p_plant and k.ts <= now_s and k.covered_s > 0));

  -- R1: each known inverter by its own uploads: when we first saw each new device time. One
  -- with no row in 2 days is a ghost (replaced, removed) and not listed (SOLAR-555).
  -- L1 (SOLAR-716): the live sample from the same newest rows: the inverters in the newest
  -- minute summed (one left out of it, SOLAR-296, adds nothing), each rounded first; one shared
  -- pack's charge from the first inverter by order (every one reads the same BMS), else the mean
  -- of the ones that read one. Carried rows count, as the poll keeps them (carry/skip).
  for inv in
    select y.*,
           sum(round(y.pv_w)) filter (where y.ts = y.top) over () as l_pv,
           sum(round(y.load_w)) filter (where y.ts = y.top) over () as l_load,
           sum(round(y.grid_w)) filter (where y.ts = y.top) over () as l_grid,
           sum(round(y.bw)) filter (where y.ts = y.top) over () as l_batt,
           -- the battery's direction from the watts as read, not rounded: no deadband
           sum(y.bw) filter (where y.ts = y.top) over () as l_braw,
           avg(y.soc) filter (where y.soc > 0 and y.ts = y.top) over () as l_avg,
           first_value(case when y.soc > 0 and y.ts = y.top then y.soc end)
             over (order by (y.soc > 0 and y.ts = y.top) desc nulls last, y.ord, y.sn
                   rows between unbounded preceding and unbounded following) as l_first
      from (select i.sn, x.dev, x.batt_w, x.ts, x.pv_w, x.load_w, x.grid_w, x.bw, x.soc, u.seen, u.k, u.first,
                   coalesce(mi.ord, 9999) as ord, max(x.ts) over () as top
              from plants.inverter_info i
              left join lateral (
                select extract(epoch from (private.device_ts(r.device_time) at time zone tz))::bigint as dev,
                       case when r.ts > now_s - 900 then r.batt_w end as batt_w, r.ts,
                       r.pv_w, r.load_w, r.grid_w, r.batt_w as bw, r.batt_soc as soc
                  from public.readings r
                 where r.sn = i.sn and r.plant_id = p_plant and r.ts > now_s - 2 * 86400 and r.ts <= now_s
                 order by r.ts desc limit 1) x on true
              left join plants.meta_info mi on mi.sn = i.sn
              cross join lateral (
                select max(q.f) as seen, min(q.f) as first, count(*) as k
                  from (select min(r.ts) as f from public.readings r
                         where r.sn = i.sn and r.plant_id = p_plant and r.ts > now_s - 1800 and r.ts <= now_s
                           and private.device_ts(r.device_time) is not null   -- an impossible time is no upload
                         group by r.device_time) q) u
             where i.plant_id = p_plant and x.ts is not null) y
     order by y.sn
  loop
    n_inv := n_inv + 1;
    if n_inv = 1 then
      live := jsonb_build_object('ts', inv.top, 'pv', inv.l_pv, 'load', inv.l_load, 'grid', inv.l_grid, 'batt', inv.l_batt,
        'battSign', sign(inv.l_braw),
        'soc', round(case when c.battery_banks = 'shared' then inv.l_first else inv.l_avg end));
    end if;
    -- the inverter's hold (the one rule, as stored: private.hold_s) and the poll's minute: an upload
    -- seen longer ago than that is late; past 15 minutes, or 3 minutes more than that if its hold is
    -- longer (a slow logger is late before it is offline), not reporting
    if holds is null then
      holds := coalesce((select jsonb_object_agg(h.sn, h.hold_s) from private.hold_s(p_plant, now_s, 'live') h), '{}');
    end if;
    rh := coalesce((holds->>inv.sn)::int, 360) + 60;
    -- one device time across the whole half hour: that upload is older than the window
    if inv.k = 1 and inv.first <= now_s - 1740 then inv.seen := null; end if;
    age := now_s - inv.seen;
    -- an upload already over 15 min old by its own clock when first seen is old news (R1)
    st := case when inv.seen is null or age > greatest(900, rh + 180) or inv.seen - inv.dev > 900 then 'not_reporting'
               when age > rh then 'late' else 'on_time' end;
    if st = 'not_reporting' then n_off := n_off + 1; elsif st = 'late' then n_late := n_late + 1; end if;
    if st = 'on_time' then due := least(due, inv.seen + rh + 1);
    elsif st = 'late' then due := least(due, inv.seen + greatest(900, rh + 180) + 1); end if;
    invs := invs || jsonb_build_object(inv.sn, jsonb_build_object('state', st, 'readAt', inv.dev, 'seenAt', inv.seen, 'rhythm', rh,
      -- B1 per inverter: the brand's sign, no threshold; none without a reading in 15 min
      'batt', case when inv.batt_w is null then 'unknown' when inv.batt_w > 0 then 'charging'
                   when inv.batt_w < 0 then 'discharging' else 'idle' end));
  end loop;

  -- R2
  n.first_read := coalesce(o.first_read, false) or plants.has_reading(p_plant, now_s);
  -- Paused: no paid (or free-week) place holds the plant; a refused login is a reason, not a pause
  if not exists (select 1 from billing.seats se
                   cross join lateral billing.accounts_live(array[se.account], p_at) al
                  where se.plant = p_plant and se.chosen_at <= p_at and (se.closed_at is null or se.closed_at > p_at)
                    and al.account = se.account and al.live and not al.must_choose) then status := 'paused';
  elsif not n.first_read then
    status := case when exists (select 1 from history.imports i where i.plant = p_plant and i.status = 'open')
                   then 'setting_up' else 'no_reading' end;
  elsif n_inv = 0 then status := case when last_ts > now_s - 900 then 'live' else 'offline' end;
  elsif n_off = n_inv then status := 'offline';
  elsif n_off + n_late > 0 then status := 'delayed';
  else status := 'live';
  end if;

  -- R3, R4: the logins that can read the plant, worded once
  -- only the links that still reach the plant: a removed route's login says nothing (R3)
  select array_agg(plants.login_word(l.id, p_at) order by l.id) filter (where lp.gone_at is null),
         count(*), coalesce(bool_and(lp.gone_at is not null), false),
         max(l.last_try_at) filter (where lp.gone_at is null)
    into words, n_links, all_gone, last_try
    from plants.login_plants lp join plants.logins l on l.id = lp.login
   where lp.plant = p_plant and l.status <> 'disabled';
  login := case when n_links = 0 or words is null then null
                when 'ok' = any (words) then 'ok'
                when 'reconnected' = any (words) then 'reconnected'
                when 'not_answering' = any (words) then 'not_answering'
                when 'couldnt_refresh' = any (words) then 'couldnt_refresh'
                else 'needs_reconnect' end;
  -- every login refused: said at once, while its last readings are still fresh or its history
  -- still loading, as nothing more will come (SOLAR-736)
  if status in ('delayed', 'offline', 'no_reading')
     or (status in ('live', 'setting_up') and login = 'needs_reconnect' and not all_gone) then
    reason := case
      when n_links = 0 or all_gone then 'plant_gone'
      when login = 'needs_reconnect' then 'login_refused'
      when login = 'reconnected' then 'reconnected'
      when login = 'not_answering' then 'brand_down'
      when login = 'couldnt_refresh' or last_try < p_at - interval '3 minutes' then 'our_side'
      else 'not_uploading' end;
    -- reasons turn on the logins' clocks: look again each minute
    due := least(due, now_s + 60);
  end if;

  -- G1, G3: one read of the grid minutes (SOLAR-716): the last 20 min, or back to the last
  -- build's newest minute when that is older (at most a day)
  g3_lo := greatest(coalesce(o.grid_seen_ts, now_s - 600), now_s - 86400) + 1;
  g_lo := least(now_s - 1200, g3_lo);
  with g as materialized (select * from private.grid_minutes(p_plant, g_lo, now_s + 60)),
  g3 as (select max(g.ts) filter (where g.present) as on_ts, max(g.ts) as last_ts,
                count(*) filter (where not g.present) as off_all
           from g where g.ts >= g3_lo)
  select g1.ts as g1_ts, g1.present as g1_on, g1.until as g1_until, g3.on_ts, g3.last_ts, g3.off_all,
         (select count(*) from g where g.ts > g3.on_ts and not g.present) as off_after,
         array(select g.ts from g where not g.present order by g.ts) as offs
    into m
    from g3 left join lateral (
      -- G1: the newest minute of the one grid rule whose evidence still holds (grid_minutes' until)
      select g.ts, g.present, g.until from g where g.ts >= now_s - 1200 and g.until >= now_s
       order by g.ts desc limit 1) g1 on true;
  g_ts := m.g1_ts; g_on := m.g1_on; offs := m.offs;
  g_now := case when g_ts is null then 'unknown' when g_on then 'on' else 'off' end;
  if g_ts is not null then due := least(due, m.g1_until + 1); end if;

  -- G3: every known minute since the last build is counted once: On ends the Off run, Off adds to it
  n.grid_on_at := coalesce(o.grid_on_at,
    (select coalesce(max(g.ts), 0) from private.grid_minutes(p_plant, now_s - 2 * 86400, now_s) g where g.present));
  -- the first build counts the Off minutes since the last On of the 2 days before, and keeps a plant
  -- the old detection had as off-grid off-grid, so no plant reads as an outage after the release
  n.grid_off_n := coalesce(o.grid_off_n,
    greatest(case when c.features_source = 'detected' and c.has_grid = false then 1440 else 0 end,
             (select count(*) from private.grid_minutes(p_plant, n.grid_on_at + 1, now_s - 600) g where not g.present)));
  n.grid_seen_ts := coalesce(o.grid_seen_ts, now_s - 600);
  n.grid_on_from := o.grid_on_from;
  if m.last_ts is not null then
    if m.on_ts is not null then
      n.grid_off_n := m.off_after;
      n.grid_on_at := greatest(n.grid_on_at, m.on_ts);
    else
      n.grid_off_n := n.grid_off_n + m.off_all;
    end if;
    n.grid_seen_ts := m.last_ts;
  end if;
  -- the 7-day run: On now, with no gap of over 10 min in its On minutes
  if g_now = 'on' then
    n.grid_on_from := case when o.grid_on_from is null or coalesce(o.grid_on_at, 0) < g_ts - 600 - 60 then g_ts else o.grid_on_from end;
    n.grid_on_at := greatest(n.grid_on_at, g_ts);
    n.grid_off_n := 0;
  elsif g_now = 'off' then
    n.grid_on_from := null;
  end if;
  uses := case when c.features_source = 'user' then c.has_grid end;
  kind := case when g_now = 'on' then 'grid'
               when uses is false then 'off_grid'
               when uses is null and n.grid_off_n >= 1440 then 'off_grid'
               when g_now = 'off' then 'outage'
               else 'grid' end;
  -- the outage's start: the first Off minute after the last On (G2). From the read above when it
  -- reaches back to the last On; else the last build's, the last On unchanged, until the plant's
  -- 5-minute slot, which reads back (a late brand-history minute can move the start); else read back.
  if kind = 'outage' then
    if n.grid_on_at + 1 >= g_lo then
      since := (select min(x) from unnest(offs) x where x > n.grid_on_at);
    elsif not p_full and extract(epoch from o.built_at) >= slot and o.grid_on_at = n.grid_on_at
          and o.answer->'grid'->>'since' is not null then
      since := (o.answer->'grid'->>'since')::bigint;
    else
      since := (select min(g.ts) from private.grid_minutes(p_plant, n.grid_on_at + 1, now_s + 60) g where not g.present);
    end if;
  end if;
  ask := uses is false and g_now = 'on' and n.grid_on_from is not null and now_s - n.grid_on_from >= 7 * 86400
         and (c.grid_ask_at is null or c.grid_ask_at < to_timestamp(n.grid_on_from));

  -- B1, B2: the live sample's battery (L1), by the brand's sign (+ = charging), no threshold; none
  -- when the sample is over 15 min old
  if coalesce(c.has_battery, true) then
    if (live->>'ts')::bigint > now_s - 900 then
      l_ts := (live->>'ts')::bigint; l_w := (live->>'batt')::float8; l_soc := (live->>'soc')::float8;
      l_sign := (live->>'battSign')::int;
    end if;
    -- fresh: a reading read this time, not carried from an older upload, in the last 3 min
    select max(r.ts) into fresh from public.readings r
     where r.plant_id = p_plant and r.ts > now_s - 180 and r.ts <= now_s and not r.carried;
    if l_ts is not null and l_w is not null and fresh is not null
       and abs(l_w) >= 200 and c.battery_kwh > 0 and c.battery_reserve_pct is not null and l_soc is not null then
      if l_w < 0 then
        to_empty := round(greatest(l_soc - c.battery_reserve_pct, 0) / 100.0 * c.battery_kwh / (abs(l_w) / 1000.0) * 60);
      else
        to_full := round(greatest(100 - l_soc, 0) / 100.0 * c.battery_kwh / (l_w / 1000.0) * 60);
      end if;
    end if;
    batt := jsonb_build_object(
      'dir', case when l_sign is null then 'unknown' when l_sign > 0 then 'charging' when l_sign < 0 then 'discharging' else 'idle' end,
      'w', l_w, 'soc', l_soc, 'toEmpty', to_empty, 'toFull', to_full);
    if l_ts is not null then due := least(due, l_ts + 901); end if;
    if to_empty is not null or to_full is not null then due := least(due, fresh + 181); end if;
  end if;

  -- D1, D2, D3: today from the 5-minute blocks (SOLAR-790), from the day's first; none before it.
  -- The sums of the blocks that start over 35 min ago are kept (n.sums) and grow by the blocks since;
  -- the newer ones are summed each time: the open block is the builder's, to the latest reading, and
  -- an upload can date its reading up to 30 min back (plants.blocks_build), changing the ones before. What sums the whole day again: a new day (or the
  -- same one in another time zone), another battery sign decision, or blocks that changed behind
  -- them (built again since the last build; p_full: plants.now_banked, a refill's end).
  newday := o.answer->>'day' is distinct from d::text or (o.answer->>'dayStart')::bigint is distinct from lo;
  cut := greatest(lo, (now_s / 300) * 300 - 2100);
  again := p_full or newday or o.sums->>'sign' is distinct from sgn or coalesce((o.sums->>'upto')::bigint > cut, true)
           -- a block behind the kept sums built again since the last build (a refill's day, the nightly
           -- rebuild, a late upload): whatever rebuilt it (SOLAR-790). A block's time is its build's
           -- start, and a build may commit after this one read: 2 minutes back covers a build (each
           -- commits within the minute), and stays under the 5 minutes between the poll's last build
           -- of a block (30 min back) and its kept sum (35 min back)
           or exists (select 1 from plants.inverter_5m k where k.plant_id = p_plant and k.ts >= lo
                         and k.ts < (o.sums->>'upto')::bigint and k.built_at > o.built_at - interval '2 minutes');
  kept := case when not again then o.sums end;
  select to_jsonb(s) || jsonb_build_object('day', d, 'upto', cut, 'sign', sgn) into n.sums
    from plants.block_sums(p_plant, coalesce((kept->>'upto')::bigint, lo), cut, kept) s;
  select s.k, coalesce(s.pv, 0) / 60000 as pv, coalesce(s.load, 0) / 60000 as load, coalesce(s.imp, 0) / 60000 as imp,
         coalesce(s.exp, 0) / 60000 as exp, coalesce(s.chg, 0) / 60000 as chg, coalesce(s.dischg, 0) / 60000 as dischg
    into t from plants.block_sums(p_plant, cut, nxt, n.sums) s;
  -- SOLAR-789: battery in and out today are the inverters' own day counters, summed per inverter as
  -- the finished days are; the minutes' plant sum nets two inverters charging and discharging at once
  select * into ic from plants.inverter_counters(p_plant, lo);
  if t.k > 0 and ic.chg is not null then t.chg := ic.chg; t.dischg := ic.dischg; end if;
  -- D4: every 5 min, and at once on a new day, whoever builds it, so no minute shows today's figures
  -- with yesterday's trends; a reader's save leaves the 5-minute ones to the job (p_trends)
  tick := newday or o.trends_at is null or (p_trends and extract(epoch from o.trends_at) < slot);
  -- SOLAR-715: today's flows from the day's 5-minute blocks, with the trends and whenever the sums
  -- are made again, brought down to today's totals at each build as a past day's are (day_split)
  n.flows := case when again or tick then jsonb_build_object('f', coalesce(plants.day_flows_raw(p_plant, d), '{}')) else o.flows end;
  if t.k > 0 then
    fl := plants.day_split(array(select x::float8 from jsonb_array_elements_text(n.flows->'f') x),
                           array[round(t.pv::numeric, 2), round(t.load::numeric, 2), round(t.imp::numeric, 2),
                                 round(t.exp::numeric, 2), round(t.chg::numeric, 2), round(t.dischg::numeric, 2)]::float8[],
                           coalesce(c.has_battery, true), coalesce(kind, '') <> 'off_grid');
    -- from the kWh as sent below, so a figure printed from them agrees (SOLAR-729)
    select * into m from plants.day_ratios(round(t.load::numeric, 2)::float8, round(t.imp::numeric, 2)::float8, c.tariff_import);
    today := jsonb_build_object(
      'pv', round(coalesce(t.pv, 0)::numeric, 2), 'load', round(coalesce(t.load, 0)::numeric, 2),
      'imp', round(coalesce(t.imp, 0)::numeric, 2), 'exp', round(coalesce(t.exp, 0)::numeric, 2),
      'chg', round(coalesce(t.chg, 0)::numeric, 2), 'dischg', round(coalesce(t.dischg, 0)::numeric, 2),
      -- one formula (plants.day_ratios): what the house used that the grid did not supply, at the rate
      'saved', round(m.saved::numeric, 2),
      'independence', round(m.independence::numeric, 1),
      'flows', jsonb_build_object(
        'pvHome', round(fl[1]::numeric, 4), 'pvBatt', round(fl[2]::numeric, 4), 'pvGrid', round(fl[3]::numeric, 4),
        'battHome', round(fl[4]::numeric, 4), 'battGrid', round(fl[5]::numeric, 4),
        'gridHome', round(fl[6]::numeric, 4), 'gridBatt', round(fl[7]::numeric, 4)));
  end if;

  -- SOLAR-715: every figure from one place (plants.now_figures). The finished days' part (n.base)
  -- is worked out once a day, in the build that turns the day, and again when its rows change
  -- (plants.base_version: a day row built again by plants.day_energy_run after a refill, the
  -- brand's finished row or a battery or grid setting; a brand month row synced)
  n.base := case when not p_full and not newday and o.base->'v' = plants.base_version(p_plant)
                 then o.base else plants.now_base(p_plant, d) end;
  -- today's trend from the kWh as sent in today (to 0.01), so its shown figure is the tile's (SOLAR-794)
  fig := plants.now_figures(p_plant, p_at, n.base, today, case when not tick then o.trends end,
                            case when t.k > 0 then array[round(t.pv::numeric, 2), round(t.load::numeric, 2), round(t.imp::numeric, 2)]::float8[] end, ic.life);
  n.trends := fig->'trends';
  n.trends_at := case when tick then p_at else o.trends_at end;
  -- trends left to the job by a reader's save are due now, not at the next slot
  due := least(due, case when tick or extract(epoch from n.trends_at) >= slot then slot + 300 else now_s end);

  -- D5: a refill queued or running; today's gaps it is fetching, or that are lost for good
  fetching := exists (select 1 from history.days x where x.plant = p_plant and x.status = 'queued' and x.why = 'gap');
  select coalesce(jsonb_agg(jsonb_build_object('from', greatest(g.from_ts, lo), 'to', least(g.to_ts, nxt), 'state', s.state)
                            order by g.from_ts), '[]'::jsonb)
    into gaps
    from private.gaps g
    cross join lateral (select g.from_ts - g.from_ts % 60 + 60 as h_lo, g.to_ts - g.to_ts % 60 as h_hi) w
    cross join lateral (
      -- lost: the day's refill is over and the hole is still empty, so the brand had nothing for it
      select case when exists (select 1 from history.days x where x.plant = p_plant and x.day = d and x.kind = 'minutes' and x.status = 'queued') then 'fetching'
                  when exists (select 1 from history.days x where x.plant = p_plant and x.day = d and x.kind = 'minutes' and x.why = 'gap'
                                  and x.status in ('done', 'given_up'))
                   -- nothing inside the hole: no reading, no history sample, no summed block with more
                   -- seconds than its time outside the hole (an inverter block's would count the reading
                   -- before the hole held into it)
                   and not exists (select 1 from public.readings r where r.plant_id = p_plant and r.ts > g.from_ts and r.ts < g.to_ts)
                   and not exists (select 1 from public.inverter_history h where h.plant_id = p_plant and h.ts > g.from_ts and h.ts < g.to_ts
                                      and (h.pv_w is not null or h.load_w is not null or h.grid_w is not null or h.batt_w is not null))
                   -- (the hole's minutes: after the one read before it, up to the one read after it)
                   and not exists (select 1 from plants.inverter_5m k where k.plant_id = p_plant and k.sn = ''
                                      and k.ts > w.h_lo - 300 and k.ts < w.h_hi
                                      and k.covered_s > 300 - greatest(0, least(k.ts + 300, w.h_hi) - greatest(k.ts, w.h_lo)))
                  then 'lost' end as state) s
   where g.plant_id = p_plant and g.to_ts > lo and g.from_ts < nxt and s.state is not null;
  if fetching then due := least(due, now_s + 60); end if;

  n.due_at := to_timestamp(greatest(due, now_s + 1));
  n.answer := jsonb_build_object(
    'at', now_s, 'day', d, 'dayStart', lo, 'nextMidnight', nxt, 'tz', tz,
    'status', status, 'reason', reason, 'login', login,
    'brand', (select b2.display_name from plants.brands b2 where b2.code = plants.brand_of(p_plant)),
    'lastTs', last_ts,
    -- L1: live watts and charge; nothing read in 2 days keeps the last sample
    'live', coalesce(live, o.answer->'live'),
    'inverters', invs, 'late', n_late, 'notReporting', n_off, 'total', n_inv,
    'grid', jsonb_build_object('now', g_now, 'at', g_ts, 'kind', kind, 'uses', uses, 'since', since, 'askBack', ask),
    'battery', batt,
    -- SOLAR-794: whether the page shows a battery (was the app's): the owner's or detection's
    -- setting; not decided, once a charge reads (a home with none read as a dead battery at 0 W,
    -- SOLAR-348); null before any saved minute (the box stays, SOLAR-623)
    'hasBattery', case when c.has_battery is not null then c.has_battery
                       when last_ts is null then null
                       else coalesce((coalesce(live, o.answer->'live')->>'soc')::float8 > 0, false) end,
    -- every period's figures and trends in one set, read by every screen (SOLAR-795)
    'figures', fig - 'trends',
    -- the past days' stamp: it changes when a day row is built again (a refill, a rebuild) or the
    -- battery's sign is turned on the stored minutes, so a day graph kept in the browser is asked
    -- for again (SOLAR-717)
    'dayRev', left(md5((n.base->'v')::text || coalesce(c.batt_sign_updated_at::text, '')), 8),
    'fetching', fetching, 'gaps', gaps);
  return n;
end $function$;;

CREATE OR REPLACE FUNCTION history.bank_minutes(p_id bigint, p_claim uuid, p_rows jsonb, p_source text, p_at timestamp with time zone DEFAULT now())
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
 SET lock_timeout TO '1s'
 SET statement_timeout TO '10s'
AS $function$
declare pl bigint := history.held('day', p_id, p_claim, p_at); n int;
begin
  perform set_config('billing.guarded', 'on', true);
  n := public.q_insert_recovered(pl, p_rows, p_source);
  perform set_config('billing.guarded', 'off', true);
  -- a build holds the plant's locks for well under a second; the 5 s only spares a slow one a refill's retry
  if n > 0 then perform set_config('lock_timeout', '5s', true); end if;
  -- the plant feed's minutes are plant sums: their blocks, where no inverter's own covers them (SOLAR-790)
  if n > 0 and p_source = 'plantfeed' then
    perform plants.minute_blocks(pl, (select min((r->>'ts')::bigint) from jsonb_array_elements(p_rows) r),
                                     (select max((r->>'ts')::bigint) from jsonb_array_elements(p_rows) r) + 1);
  end if;
  if n > 0 then
    perform plants.now_banked(pl, p_rows, p_at);
  end if;
  return n;
end $function$;;

CREATE OR REPLACE FUNCTION public.api_string_health(p_plant bigint DEFAULT NULL::bigint)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
  with pl as (select public.my_plant(p_plant) as id),
  z as (select public.plant_tz((select id from pl)) as tz),
  t as (
    select public.day_start_epoch_tz(public.today_tz((select tz from z)), (select tz from z)) as t0,
           extract(epoch from now())::bigint as nw
  ),
  w as (select greatest((select nw from t) - (select t0 from t), 60) as len),
  days as (
    select g as k, public.day_start_epoch_tz(public.today_tz((select tz from z)) - g, (select tz from z)) as d0
      from generate_series(0, 14) g
  ),
  used as (
    select b.sn, b.no
      from plants.string_5m b
     where b.plant_id = (select id from pl)
       and b.ts >= (select d0 from days where k = 14)
       and b.max_w >= 50
     group by b.sn, b.no
  ),
  s as (
    -- each day's kWh to the same time of day as now, from the 5-minute blocks (SOLAR-790): a past
    -- day's block that time falls in counts for its part up to it, as today's open block does
    select d.k, b.sn, b.no, sum(b.wh * case when d.k = 0 then 1.0 else least(1.0, (d.d0 + (select len from w) - b.ts) / 300.0) end) / 1000.0 as kwh
      from days d
      join plants.string_5m b on b.plant_id = (select id from pl) and b.ts >= d.d0 and b.ts < d.d0 + (select len from w)
      join used u on u.sn = b.sn and u.no = b.no
     group by d.k, b.sn, b.no
  ),
  tot as (
    select k, sn, kwh,
           sum(kwh) over (partition by k, sn) as inv_kwh,
           sum(kwh) over (partition by k) as plant_kwh,
           no
      from s
  ),
  shares as (
    select k, sn, no, kwh, plant_kwh,
           case when inv_kwh > 0 then kwh / inv_kwh end as inv_share,
           case when plant_kwh > 0 then kwh / plant_kwh end as plant_share
      from tot
  ),
  usual as (
    select sn, no, avg(inv_share) as inv_share, avg(plant_share) as plant_share
      from shares
     where k between 1 and 14 and plant_kwh > 1
     group by sn, no
  ),
  hist as (
    select count(distinct k) as n from shares where k between 1 and 14 and plant_kwh > 1
  ),
  batt as (
    select r.sn, max(r.batt_soc) >= 98 as full
      from public.readings r
     where r.plant_id = (select id from pl) and r.ts >= (select t0 from t)
     group by r.sn
  ),
  last as (
    select st.sn, max(st.ts) as ts
      from public.strings st
     where st.plant_id = (select id from pl) and st.ts >= (select t0 from t)
     group by st.sn
  ),
  inv as (
    select u.sn,
           jsonb_agg(jsonb_build_object(
             'no', u.no,
             'todayKwh', round(coalesce(td.kwh, 0)::numeric, 2),
             'todayInvShare', round(td.inv_share::numeric, 4),
             'todayPlantShare', round(td.plant_share::numeric, 4),
             'usualInvShare', round(us.inv_share::numeric, 4),
             'usualPlantShare', round(us.plant_share::numeric, 4)) order by u.no) as strings
      from used u
      left join shares td on td.k = 0 and td.sn = u.sn and td.no = u.no
      left join usual us on us.sn = u.sn and us.no = u.no
     group by u.sn
  )
  -- the check itself: plants.string_check (SOLAR-794)
  select plants.string_check(jsonb_build_object(
    'historyDays', (select n from hist),
    'todayKwh', round(coalesce((select max(plant_kwh) from shares where k = 0), 0)::numeric, 2),
    'inverters', coalesce((select jsonb_agg(jsonb_build_object(
        'sn', i.sn,
        'battFull', coalesce(b.full, false),
        'lastTs', l.ts,
        'strings', i.strings) order by i.sn)
      from inv i left join batt b on b.sn = i.sn left join last l on l.sn = i.sn), '[]'::jsonb)))
$function$;;

CREATE OR REPLACE PROCEDURE private.history_delete_run(IN p_cap interval DEFAULT '00:00:45'::interval, IN p_batch integer DEFAULT 5000)
 LANGUAGE plpgsql
AS $procedure$  -- no SET clause: a procedure with one cannot COMMIT
declare
  started timestamptz := clock_timestamp();
  q record;
  c record;
  t text;
  k text;
  n bigint;
  pass_rows bigint;
  t0 timestamptz;
  got boolean;
  no_fence boolean := false;
  busy bigint[] := '{}';   -- plants whose last step met a lock: the next run takes them
  details jsonb;
begin
  if not private.jobs_on() then return; end if;   -- a restored copy deletes nothing (0339)
  -- one run at a time; a session lock, as each commit lets transaction locks go
  if not pg_try_advisory_lock(8, 6590) then return; end if;

  <<plants>>
  loop
    exit when clock_timestamp() - started > p_cap;
    -- without the fence this run, only plants already fenced
    select * into q from private.history_delete_queue where (not no_fence or fenced_at is not null)
       and plant_id <> all (busy)
     order by queued_at, plant_id limit 1;
    exit when not found;

    -- the writers with no version check that began before the plant was listed end first;
    -- try, never queue for it (a queued take would stall every writer behind it)
    if q.fenced_at is null then
      t0 := clock_timestamp();
      got := false;
      for i in 1..50 loop
        if pg_try_advisory_xact_lock(8, 659) then got := true; exit; end if;
        perform pg_sleep(0.1);
      end loop;
      if not got then no_fence := true; continue; end if;
      update private.history_delete_queue
         set fenced_at = clock_timestamp(), wait_ms = wait_ms + round(extract(epoch from clock_timestamp() - t0) * 1000)
       where plant_id = q.plant_id;
      commit;
    end if;

    pass_rows := 0;
    -- raw minutes: one day partition at a time
    for c in select ch.oid::regclass::text as rel, pa.relname as parent
               from pg_inherits i join pg_class ch on ch.oid = i.inhrelid join pg_class pa on pa.oid = i.inhparent
              where i.inhparent in ('public.readings'::regclass, 'public.strings'::regclass)
              order by pa.relname, ch.relname loop
      loop
        exit plants when clock_timestamp() - started > p_cap;
        t0 := clock_timestamp();
        begin
          execute format('delete from %s where ctid = any (array(select ctid from %s where plant_id = $1 limit $2))', c.rel, c.rel)
            using q.plant_id, p_batch;
          get diagnostics n = row_count;
        exception when undefined_table then
          n := 0;   -- the nightly rollup dropped the day meanwhile
        end;
        update private.history_delete_queue
           set raw_ms = raw_ms + round(extract(epoch from clock_timestamp() - t0) * 1000),
               counts = counts || jsonb_build_object(c.parent, coalesce((counts->>c.parent)::bigint, 0) + n)
         where plant_id = q.plant_id;
        commit;
        pass_rows := pass_rows + n;
        exit when n < p_batch;
      end loop;
    end loop;

    -- a rollup slice that read the raw rows before they went ends first, so its 5-minute
    -- rows are there to delete below (it holds (8, 651) exclusive; nothing is locked here).
    -- Tried, not waited for: the run keeps to its cap; the next run carries on.
    t0 := clock_timestamp();
    got := false;
    for i in 1..50 loop
      if pg_try_advisory_xact_lock_shared(8, 651) then got := true; exit; end if;
      perform pg_sleep(0.1);
    end loop;
    exit plants when not got;
    update private.history_delete_queue set wait_ms = wait_ms + round(extract(epoch from clock_timestamp() - t0) * 1000)
     where plant_id = q.plant_id;
    commit;

    -- sources before what is made from them
    foreach t in array array['public.agg_minute', 'public.inverter_history', 'public.readings_5m', 'public.strings_5m',
                             'public.agg_5m', 'public.inverter_history_5m', 'public.plant_energy',
                             'private.gaps', 'plants.day_energy', 'plants.inverter_5m',
                             'plants.string_5m', 'plants.plant_5m', 'plants.day_checks', 'plants.inverter_holds', 'plants.inverter_spans',
                             'history.month_fetches',
                             'history.totals_days'] loop
      k := split_part(t, '.', 2);
      loop
        exit plants when clock_timestamp() - started > p_cap;
        t0 := clock_timestamp();
        execute format('delete from %s where ctid = any (array(select ctid from %s where plant_id = $1 limit $2))', t, t)
          using q.plant_id, p_batch;
        get diagnostics n = row_count;
        update private.history_delete_queue
           set rest_ms = rest_ms + round(extract(epoch from clock_timestamp() - t0) * 1000),
               counts = counts || jsonb_build_object(k, coalesce((counts->>k)::bigint, 0) + n)
         where plant_id = q.plant_id;
        commit;
        pass_rows := pass_rows + n;
        exit when n < p_batch;
      end loop;
    end loop;

    -- a whole pass found nothing: the last step takes the settings of a plant nobody keeps
    -- (SOLAR-749; plants.purge looks again, under the plant's lock), then it is done
    update private.history_delete_queue set passes = passes + 1 where plant_id = q.plant_id;
    if pass_rows = 0 then
      begin
        details := plants.purge(q.plant_id);
      exception when lock_not_available or deadlock_detected then
        busy := busy || q.plant_id;
      end;
    end if;
    if pass_rows = 0 and q.plant_id <> all (busy) then
      insert into private.history_delete_log (plant_id, caller, timeout, wait_ms, raw_ms, rest_ms, counts)
      select plant_id, 'worker', current_setting('statement_timeout', true), wait_ms, raw_ms, rest_ms, counts || coalesce(details, '{}')
        from private.history_delete_queue where plant_id = q.plant_id;
      delete from private.history_delete_queue where plant_id = q.plant_id;
    end if;
    commit;
  end loop;

  perform pg_advisory_unlock(8, 6590);
end $procedure$;;

revoke all on function plants.block_inverters(bigint, bigint, bigint), plants.block_rows(bigint, bigint, bigint),
  plants.block_sums(bigint, bigint, bigint, jsonb),
  plants.minute_blocks(bigint, bigint, bigint)
  from public, anon, authenticated;
drop function plants.minute_sums(bigint, bigint, bigint, jsonb);

-- the readings' trigger before the updates below, so this takes its locks in the poll's order
-- (readings, inverter_5m, now, day_energy: no deadlock with a save, re-check 10); a poll's save waits
-- from here to the commit. The last hour's readings, which came meanwhile, merged in
create or replace trigger spans_on_readings after insert on public.readings
  referencing new table as new_rows for each statement execute function plants.spans_on_readings();
select plants.spans_seen(e.plant_id, e.sn, e.from_ts, e.last_ts)
  from plants.spans_evidence(null, extract(epoch from now())::bigint - 3600) e
 order by e.plant_id, e.sn, e.from_ts;

-- blocks stored summed keep one battery sign, "+ = charging", read so whatever the sign setting
-- (plants.block_rows). 2b stored them in the brand's sign by the plant's setting: turn round the
-- ones whose plant reads "+ = discharging" (the default). Backed up before the release.
update plants.inverter_5m o
   set batt_pos_wh = o.batt_neg_wh, batt_neg_wh = o.batt_pos_wh, built_at = now()
 where o.sn = ''
   and coalesce((select s.batt_positive_means from plants.settings s where s.plant_id = o.plant_id), 'discharging') = 'discharging';

-- today's kept sums were the minutes', cut at a minute: the first build sums the day from the blocks
update plants.now set sums = null where sums is not null;

-- day rows not final, built before the figures read the blocks, for days that have blocks: built
-- again from them by plants.day_energy_run (a row of another sign decision is due, plants.past_days; as 0359)
update plants.day_energy d set sign_at = '-infinity'
 where not d.final
   and exists (select 1 from plants.inverter_5m k where k.plant_id = d.plant_id and k.covered_s > 0
                 and k.ts >= public.day_start_epoch_tz(d.day, plants.tz(d.plant_id))
                 and k.ts < public.day_start_epoch_tz(d.day + 1, plants.tz(d.plant_id)));
commit;
