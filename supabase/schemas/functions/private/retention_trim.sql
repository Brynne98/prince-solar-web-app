CREATE OR REPLACE PROCEDURE private.retention_trim()
 LANGUAGE plpgsql
AS $procedure$  -- no SET clause: a procedure with one cannot COMMIT
-- SOLAR-794: tables that grew for good, trimmed daily (its cron line: SOLAR-790, schedule_jobs' owner): config changes over 364 days old, gap marks
-- over 90 days old (only today's are read). Not the message tables (public.email_queue, msg.outbox,
-- msg.push_sends): their rows are the once-only keys (the history email) and the open alerts that a
-- "back" email and push are paired with, at any age. Billing events (billing.*) are kept.
begin
  if not private.jobs_on() then return; end if;   -- a restored copy deletes nothing (0339)
  perform plants.config_changes_trim();
  commit;
  delete from private.gaps g where g.to_ts < extract(epoch from now() - interval '90 days')::bigint;
  commit;
end $procedure$;
