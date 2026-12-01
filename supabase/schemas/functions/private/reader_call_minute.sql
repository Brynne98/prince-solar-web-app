CREATE OR REPLACE PROCEDURE private.reader_call_minute()
 LANGUAGE plpgsql
AS $procedure$
declare m timestamptz := date_trunc('minute', clock_timestamp());
begin
  -- 50 s past the minute, timed on the clock (pg_cron starts this run up to a second late), then
  -- the next minute's calls. The commit before them starts a new transaction, so each call's
  -- fn_calls.at is when it went out. No SET clause: a procedure with one cannot commit.
  perform pg_sleep(greatest(0, extract(epoch from m + interval '50 seconds' - clock_timestamp())));
  commit;
  perform private.reader_call(m + interval '1 minute');
  commit;
end $procedure$;
