-- SOLAR-839: the newest-counter lookups (plants.inverter_counters, public.q_grid_feed_scale) look up
-- one inverter of one plant, newest first. Their generic plans had no index on both, so for an
-- inverter with no rows they read each past day table's whole (ts, sn) key: ~734 pages a lookup at
-- today's size, growing with every plant's rows a day (prod 8 Dec: counters 7.9k pages warm for a
-- plant with no readings). This index answers each in a few pages a day table.
-- A partitioned index: made on every day table now, and on each new one as it is made.
begin;
create index if not exists readings_plant_sn_ts_idx on public.readings (plant_id, sn, ts desc);
commit;
