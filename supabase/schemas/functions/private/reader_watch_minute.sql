CREATE OR REPLACE PROCEDURE private.reader_watch_minute()
 LANGUAGE plpgsql
AS $procedure$
declare m timestamptz := date_trunc('minute', clock_timestamp()); s int;
begin
  -- one pg_cron run a minute: a look every 5 s from 8 s to 43 s, and one at 56 s for the next
  -- minute's calls (SOLAR-711). Each look commits, so a re-call's request goes out at once (pg_net
  -- sends committed rows). A '5 seconds' job would write 17,280 cron log rows a day into the table
  -- job-check reads (SOLAR-690 review). No SET clause: a procedure with one cannot commit; every
  -- name here is schema-qualified.
  for s in select unnest(array[8, 13, 18, 23, 28, 33, 38, 43, 56]) loop
    perform pg_sleep(greatest(0, extract(epoch from m + make_interval(secs => s) - clock_timestamp())));
    perform private.reader_watch(clock_timestamp());
    commit;
  end loop;
end $procedure$;
