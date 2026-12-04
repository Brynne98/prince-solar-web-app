-- SOLAR-785 follow-up: day rows whose flows were worked out before 0352 counted a 5-minute block
-- with fewer than 5 minutes as 5 full minutes (plants.day_flows_raw). Those rows are marked out of
-- date (sign_at set to -infinity, which plants.past_days reads as due), so the day-energy job builds
-- them again with the fixed rule. Nothing is deleted: a row keeps showing until it is rebuilt. Day
-- totals don't change (they come from the brand's day rows); the split into flows does.
-- Rows: days with at least one 5-minute block of under 5 minutes, in agg_minute or agg_5m.
-- All plants. 538820, 495944 and 1000000000047 were saved first to
-- ~/Backups/prince-solar/plant-<id>-2026-12-05/.
-- Going back: nothing to undo; the job writes the rows from the stored minutes.

begin;
set local lock_timeout = '5s';

update plants.day_energy e
   set sign_at = '-infinity'
 where e.measured
   and exists (
     select 1
       from (select a.ts / 300 * 300 as ts, count(*) as n
               from public.agg_minute a
              where a.plant_id = e.plant_id
                and a.ts >= public.day_start_epoch_tz(e.day, plants.tz(e.plant_id))
                and a.ts < public.day_start_epoch_tz(e.day + 1, plants.tz(e.plant_id))
              group by 1
             union all
             select f.ts, f.n
               from public.agg_5m f
              where f.plant_id = e.plant_id
                and f.ts >= public.day_start_epoch_tz(e.day, plants.tz(e.plant_id))
                and f.ts < public.day_start_epoch_tz(e.day + 1, plants.tz(e.plant_id))) s
      where s.n < 5);

commit;
