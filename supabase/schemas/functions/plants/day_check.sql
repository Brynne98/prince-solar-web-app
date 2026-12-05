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
-- by over 5% and over 0.3 kWh (a small figure's percent says nothing). Grid per inverter is not
-- judged: an inverter's grid watts are its own current, its counter the plant's meter. Only days
-- the blocks cover at least 95% are judged (a hole is the history refill's job, and a plant's link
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
  b as (
    select sn, sum(covered_s) / (d1 - d0)::real as covered,
           sum(pv_wh) / 1000 as pv, sum(load_wh) / 1000 as load,
           sum(case when pos_out then batt_neg_wh else batt_pos_wh end) / 1000 as batt_in,
           sum(case when pos_out then batt_pos_wh else batt_neg_wh end) / 1000 as batt_out,
           sum(grid_pos_wh) / 1000 as gin, sum(grid_neg_wh) / 1000 as gout
      from plants.inverter_5m where plant_id = p_plant and ts >= d0 and ts < d1 and sn <> '' group by sn
  ),
  -- each counter's last value in the half hour before each midnight (a counter read long before
  -- midnight would leave energy out)
  c as (
    select k.sn,
           (array_agg(k.pv_total order by k.ts desc) filter (where k.ts >= d1 - 1800 and k.pv_total is not null))[1] as pv1,
           (array_agg(k.pv_total order by k.ts desc) filter (where k.ts >= d0 - 1800 and k.ts < d0 and k.pv_total is not null))[1] as pv0,
           (array_agg(k.load_total order by k.ts desc) filter (where k.ts >= d1 - 1800 and k.load_total is not null))[1] as ld1,
           (array_agg(k.load_total order by k.ts desc) filter (where k.ts >= d0 - 1800 and k.ts < d0 and k.load_total is not null))[1] as ld0,
           (array_agg(k.batt_chg_total order by k.ts desc) filter (where k.ts >= d1 - 1800 and k.batt_chg_total is not null))[1] as ch1,
           (array_agg(k.batt_chg_total order by k.ts desc) filter (where k.ts >= d0 - 1800 and k.ts < d0 and k.batt_chg_total is not null))[1] as ch0,
           (array_agg(k.batt_dis_total order by k.ts desc) filter (where k.ts >= d1 - 1800 and k.batt_dis_total is not null))[1] as ds1,
           (array_agg(k.batt_dis_total order by k.ts desc) filter (where k.ts >= d0 - 1800 and k.ts < d0 and k.batt_dis_total is not null))[1] as ds0,
           (array_agg(k.grid_in_total order by k.ts desc) filter (where k.ts >= d1 - 1800 and k.grid_in_total is not null))[1] as gi1,
           (array_agg(k.grid_in_total order by k.ts desc) filter (where k.ts >= d0 - 1800 and k.ts < d0 and k.grid_in_total is not null))[1] as gi0,
           (array_agg(k.grid_out_total order by k.ts desc) filter (where k.ts >= d1 - 1800 and k.grid_out_total is not null))[1] as go1,
           (array_agg(k.grid_out_total order by k.ts desc) filter (where k.ts >= d0 - 1800 and k.ts < d0 and k.grid_out_total is not null))[1] as go0
      from plants.inverter_5m k
     where k.plant_id = p_plant and (k.ts >= d0 - 1800 and k.ts < d0 or k.ts >= d1 - 1800 and k.ts < d1) and k.sn <> ''
     group by k.sn
  ),
  t as (
    select c.sn,
           case when c.pv1 >= c.pv0 then c.pv1 - c.pv0 end as pv, case when c.ld1 >= c.ld0 then c.ld1 - c.ld0 end as load,
           case when c.ch1 >= c.ch0 then c.ch1 - c.ch0 end as batt_in, case when c.ds1 >= c.ds0 then c.ds1 - c.ds0 end as batt_out,
           case when c.gi1 >= c.gi0 then c.gi1 - c.gi0 end as gin, case when c.go1 >= c.go0 then c.go1 - c.go0 end as gout
      from c
  ),
  -- a 5-minute logger's battery: the 7 days to p_day, the lifetime counters' rise over them
  b7 as (
    select sn, sum(covered_s) / (d1 - d7)::real as covered,
           sum(case when pos_out then batt_neg_wh else batt_pos_wh end) / 1000 as batt_in,
           sum(case when pos_out then batt_pos_wh else batt_neg_wh end) / 1000 as batt_out
      from plants.inverter_5m where plant_id = p_plant and ts >= d7 and ts < d1 and sn in (select sn from slow) group by sn
  ),
  t7 as (
    select k.sn,
           (array_agg(k.batt_chg_total order by k.ts desc) filter (where k.ts >= d1 - 1800 and k.batt_chg_total is not null))[1]
             - (array_agg(k.batt_chg_total order by k.ts desc) filter (where k.ts >= d7 - 1800 and k.ts < d7 and k.batt_chg_total is not null))[1] as batt_in,
           (array_agg(k.batt_dis_total order by k.ts desc) filter (where k.ts >= d1 - 1800 and k.batt_dis_total is not null))[1]
             - (array_agg(k.batt_dis_total order by k.ts desc) filter (where k.ts >= d7 - 1800 and k.ts < d7 and k.batt_dis_total is not null))[1] as batt_out
      from plants.inverter_5m k
     where k.plant_id = p_plant and (k.ts >= d7 - 1800 and k.ts < d7 or k.ts >= d1 - 1800 and k.ts < d1) and k.sn in (select sn from slow)
     group by k.sn
  ),
  inv as (
    select b.sn, f.figure, f.ours, f.theirs, b.covered, 1 as days
      from b join t on t.sn = b.sn
     cross join lateral (values ('pv', b.pv, t.pv), ('load', b.load, t.load),
                                ('batt_in', b.batt_in, t.batt_in), ('batt_out', b.batt_out, t.batt_out)) f(figure, ours, theirs)
     where f.theirs is not null
       and not (f.figure like 'batt%' and b.sn in (select sn from slow))
    union all
    select b7.sn, f.figure, f.ours, f.theirs, b7.covered, 7
      from b7 join t7 on t7.sn = b7.sn
     cross join lateral (values ('batt_in', b7.batt_in, t7.batt_in), ('batt_out', b7.batt_out, t7.batt_out)) f(figure, ours, theirs)
     where f.theirs >= 0   -- a counter that went back (a reset) says nothing
  ),
  p as (
    select sum(covered_s) / (d1 - d0)::real as covered, sum(bought_wh) / 1000 as bought, sum(sold_wh) / 1000 as sold
      from plants.plant_5m where plant_id = p_plant and ts >= d0 and ts < d1
  ),
  pl as (
    select '' as sn, f.figure, f.ours, f.theirs, p.covered, 1 as days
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
