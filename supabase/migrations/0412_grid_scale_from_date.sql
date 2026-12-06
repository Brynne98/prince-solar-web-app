-- SOLAR-790 item 7(a): the grid scale of the brand's totals by date. SunSynk counts Bought and Sold
-- only on the inverters with a CT (SOLAR-742), so a plant's totals are scaled by its inverters over
-- those with a CT. That scale changes when an inverter is added or removed; until now the totals
-- step used today's scale for every past year, so a plant that added a slave had its years before
-- the slave doubled. Now each day uses the scale of the inverters it had then.
-- Membership by day comes from plants.inverter_spans (an inverter counts from its first reading to
-- 2 days past its last, as the blocks count it), so nothing new is stored and a change is "set"
-- the day the new inverter first reads. Before a plant's first span its first part is used (no sign
-- of a change); spans starting within 2 days of each other after no span counts from the first. Across
-- a gap where no inverter reads the part before runs on (the brand's totals there are still counted
-- on the CT inverters), and an inverter's end counts only when the plant still reads 2 days on. q_grid_feed_scale's answer is returned apart as
-- "now": null makes the totals step wait (SOLAR-788); a plant with no span yet uses it for all days.
-- plants.day_check scales the counters of the day it checks by that day's part.
-- Known limit: a month already held (history.month_held) is not fetched again when its scale
-- changes later; no prod plant has a changed inverter set on 6 Dec 2026.
-- Going back: restore plants.day_check from 0380 and drop public.q_grid_scales; the totals step
-- before this calls q_grid_feed_scale.

begin;
set local lock_timeout = '5s';

CREATE OR REPLACE FUNCTION public.q_grid_scales(p_plant bigint)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- {parts: [{from, scale}] by plant-local date, oldest first, now: q_grid_feed_scale (null while it
  -- does not know)}. A part's scale: its inverters over those of them with a CT (an inverter's newest
  -- grid import counter above 0, as q_grid_feed_scale tells one), 1 with none. A day no span covers
  -- starts no part. No span at all: one part, now's scale (1 while now is null).
  with tz as (select plants.tz(p_plant) as z),
  f as (select public.q_grid_feed_scale(p_plant) as s),
  -- a span counts from the first start within the 2 days before it that no span already covered:
  -- inverters linked together, or back after a plant-wide gap, often first read hours apart, and
  -- that is no change of set (a slave added while the plant reads, or new after a gap, keeps its own start)
  s0 as (select s.sn, s.from_ts, s.last_ts from plants.inverter_spans s where s.plant_id = p_plant),
  sp as (
    select s.sn, (to_timestamp(coalesce(
             (select min(o.from_ts) from s0 o
               where o.from_ts between s.from_ts - 2 * 86400 and s.from_ts
                 and not exists (select 1 from s0 c where c.from_ts < o.from_ts and c.last_ts + 2 * 86400 >= o.from_ts)
                 -- after a gap only an inverter the plant had before comes back early; a new one keeps its start
                 and (o.from_ts = (select min(f.from_ts) from s0 f)
                      or exists (select 1 from s0 b where b.sn = s.sn and b.from_ts < o.from_ts))),
             s.from_ts)) at time zone tz.z)::date as d0,
           (to_timestamp(s.last_ts + 2 * 86400) at time zone tz.z)::date as d1
      from s0 s, tz
  ),
  -- the counter as q_grid_feed_scale reads it (raw readings first: a fresh plant's blocks may not
  -- hold one yet), then the blocks
  ct as (
    select x.sn, coalesce(
             (select r.grid_import_total_kwh from public.readings r
               where r.plant_id = p_plant and r.sn = x.sn and r.grid_import_total_kwh is not null
               order by r.ts desc limit 1),
             (select k.grid_in_total from plants.inverter_5m k
               where k.plant_id = p_plant and k.sn = x.sn and k.grid_in_total is not null
               order by k.ts desc limit 1), 0) > 0 as ct
      from (select distinct sp.sn from sp) x
  ),
  -- an inverter's end counts only when another inverter reads from it to 2 days on: inverters going
  -- quiet together (an outage) end hours apart, and that is a gap, no change of set
  edge as (
    select sp.d0 as d from sp
    union
    select e.d1 + 1 from sp e where exists (select 1 from sp o where o.d0 <= e.d1 + 1 and o.d1 >= e.d1 + 3)
  ),
  part as (
    select e.d, coalesce(count(distinct sp.sn)::double precision / nullif(count(distinct sp.sn) filter (where ct.ct), 0), 1) as scale
      from edge e join sp on sp.d0 <= e.d and sp.d1 >= e.d join ct on ct.sn = sp.sn, tz
     where e.d <= (now() at time zone tz.z)::date
     group by e.d
  ),
  -- a part only where the scale changes
  ch as (select p.d, p.scale, lag(p.scale) over (order by p.d) as prev from part p)
  select jsonb_build_object(
           'parts', coalesce((select jsonb_agg(jsonb_build_object('from', c.d, 'scale', c.scale) order by c.d)
                                from ch c where c.prev is distinct from c.scale),
                             jsonb_build_array(jsonb_build_object('from', null, 'scale', coalesce(f.s, 1)))),
           'now', f.s)
    from f
$function$;
revoke all on function public.q_grid_scales(bigint) from public, anon, authenticated;
grant execute on function public.q_grid_scales(bigint) to service_role;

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
  -- the grid scale of p_day's inverters (SOLAR-790 item 7): its part, before the first the first
  -- (none while q_grid_feed_scale does not know: the grid figures are not judged)
  scale double precision := (with q as materialized (select public.q_grid_scales(p_plant) as g)
                             select (e.v->>'scale')::double precision
                               from q
                              cross join jsonb_array_elements(q.g->'parts') with ordinality e(v, i)
                              where q.g->>'now' is not null
                              order by coalesce((e.v->>'from')::date <= p_day, false) desc,
                                       case when (e.v->>'from')::date <= p_day then e.i end desc nulls last, e.i
                              limit 1);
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
end $function$;

commit;
