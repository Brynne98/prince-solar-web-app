CREATE OR REPLACE PROCEDURE private.retention_trim()
 LANGUAGE plpgsql
AS $procedure$  -- no SET clause: a procedure with one cannot COMMIT
-- SOLAR-794: tables that grew for good, trimmed daily. Messages finished over 364 days ago (an
-- alert's email and its bell row; their msg.outbox and msg.push_sends rows go with them, by foreign
-- key), config changes over 364 days old, gap marks over 90 days old (only today's are read).
-- Billing events (billing.*) are kept. Each table gains a few thousand rows a year at most, so one
-- delete each, committed apart
begin
  if not private.jobs_on() then return; end if;   -- a restored copy deletes nothing (0339)
  delete from public.email_queue q
   where q.created_at < now() - interval '364 days' and q.status in ('sent', 'skipped', 'failed', 'outbox')
     and not exists (select 1 from msg.outbox o where o.event_id = q.id and o.status = 'queued');
  commit;
  perform plants.config_changes_trim();
  commit;
  delete from private.gaps g where g.to_ts < extract(epoch from now() - interval '90 days')::bigint;
  commit;
end $procedure$;
