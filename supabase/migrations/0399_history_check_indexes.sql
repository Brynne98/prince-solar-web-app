-- SOLAR-832: the history check (history.check_queue) reached ~20 of ~110 plant-days a run on production
-- and never remembered a whole day (history.minute_days empty). Each day it reads that day's minutes,
-- and history.block_gap reads the day's blocks and samples. The rows of one plant sit one to a page
-- (every plant's minute is written at the same time), and the filters (source, covered_s, pv_w) are
-- not in the indexes, so each read went to the table: a day's minutes, cold, read 767 pages and took
-- 1.6 s (6 Dec, 495944, 25 Nov); the same count from the index alone read 12 pages, 46 ms.
-- These indexes answer the check's reads from the index alone. Going back: drop the three.

begin;
set local lock_timeout = '5s';

-- history.check_queue: a day's minutes, not counting a poller's partial minute
create index agg_minute_whole on public.agg_minute (plant_id, ts) where source <> 'poller_partial';
-- history.block_gap: an inverter's blocks in a day (sum of covered_s), and any within 2 days
create index inverter_5m_plant_sn_ts on plants.inverter_5m (plant_id, sn, ts) include (covered_s);
-- history.block_gap: a day step's samples (first one, and per inverter)
create index inverter_history_pv on public.inverter_history (plant_id, ts) include (sn) where pv_w is not null;

commit;
