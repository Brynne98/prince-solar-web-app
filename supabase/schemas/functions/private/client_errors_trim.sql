CREATE OR REPLACE PROCEDURE private.client_errors_trim(IN p_batch integer DEFAULT 5000)
 LANGUAGE plpgsql
AS $procedure$  -- no SET clause: a procedure with one cannot COMMIT
declare n bigint;
begin
  if not private.jobs_on() then return; end if;   -- a restored copy deletes nothing (0339)
  loop
    delete from public.client_errors where id = any (array(
      select id from public.client_errors where at < now() - interval '364 days' order by at limit p_batch));
    get diagnostics n = row_count;
    commit;
    exit when n < p_batch;
  end loop;
end $procedure$;
