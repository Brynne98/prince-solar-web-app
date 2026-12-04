CREATE OR REPLACE FUNCTION billing.plan_link_names_trim(p_at timestamp with time zone DEFAULT now())
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare n int; ids uuid[];
begin
  if not private.jobs_on() then return 0; end if;   -- a restored copy changes nothing (0339)
  -- one anyone holds is left for tomorrow, so this job never waits for a row and can't be part of a deadlock.
  -- Every other that changes more than one link holds its account, and changes that account's only
  ids := array(
    select id from billing.plan_links
     where started_at is null
       and ((claimed_at is not null and cancelled_at is null and lapsed_at is null and linked_plants is null and link_by <= clock_timestamp())
            or (name is not null and (cancelled_at < p_at - interval '90 days'
                                      or cancelled_at is null and linked_plants is null and coalesce(lapsed_at, link_by, expires_at) < p_at - interval '90 days')))
     order by id for update skip locked);
  update billing.plan_links set lapsed_at = link_by, start_error = null
   where id = any (ids) and claimed_at is not null and cancelled_at is null and lapsed_at is null and linked_plants is null and link_by <= clock_timestamp();
  -- (linked in time and still to start: kept)
  update billing.plan_links set name = null
   where id = any (ids) and name is not null
     and (cancelled_at < p_at - interval '90 days'
          or cancelled_at is null and linked_plants is null and coalesce(lapsed_at, link_by, expires_at) < p_at - interval '90 days');
  get diagnostics n = row_count;
  return n;
end $function$;
