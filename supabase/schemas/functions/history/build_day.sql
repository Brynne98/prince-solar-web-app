CREATE OR REPLACE FUNCTION history.build_day(p_id bigint, p_claim uuid, p_at timestamp with time zone DEFAULT now())
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
 SET lock_timeout TO '5s'
 SET statement_timeout TO '30s'
AS $function$
-- SOLAR-790: a day step's blocks, once its inverters' samples are banked (history.bank_extras): the
-- plant's whole day rebuilt from the raw readings and samples, by the one builder. Returns the
-- inverter blocks written.
declare
  pl bigint := history.held('day', p_id, p_claim, p_at);
  d date := (select x.day from history.days x where x.id = p_id);
  tz text := plants.tz(pl);
begin
  -- SOLAR-813 (2): days within 2 of it are checked again (history.check_queue): an inverter's new blocks
  -- here make it count on them (history.block_gap). The lock waits for a check that is judging this
  -- plant's days on the old blocks, so its marks land before this delete, not after it
  perform pg_advisory_xact_lock(hashtext('history.minute_days'), hashtext(pl::text));
  delete from history.minute_days m
   where m.plant_id = pl and m.day_end > public.day_start_epoch_tz(d - 2, tz) and m.day_start < public.day_start_epoch_tz(d + 3, tz);
  return plants.blocks_build(pl, public.day_start_epoch_tz(d, tz), public.day_start_epoch_tz(d + 1, tz));
end $function$;
