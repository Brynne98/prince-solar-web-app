-- SOLAR-717 (2 of 2): every app tab now asks api_day (0308); the old day reply and the helpers
-- only it used go. gapMinutes and recoveredMinutes were never read.
begin;
set local lock_timeout = '5s';
drop function public.api_history(date, bigint);
drop function public.q_day_peak(bigint, date);
drop function public.q_day_gap_minutes(bigint, date);
drop function public.q_recovered_minutes(bigint, date);
commit;
