CREATE OR REPLACE FUNCTION billing.plan_link_start(p_account uuid, p_at timestamp with time zone DEFAULT now(), p_linking boolean DEFAULT false)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare
  l billing.plan_links;
  given jsonb;
begin
  if not billing.plan_link_waiting(p_account) then return false; end if;
  perform billing.lock_account(p_account);
  select * into l from billing.plan_links
   where claimed_by = p_account and started_at is null and cancelled_at is null and lapsed_at is null for update;
  if not found then return false; end if;
  -- under both locks, by the clock: linked after the end starts nothing
  if l.expires_at <= clock_timestamp() then return false; end if;
  -- bought one before linking: that is what they have
  if billing.ever_paid(p_account) then
    update billing.plan_links set cancelled_at = p_at, cancel_reason = 'paid', start_error = null where id = l.id;
    return false;
  end if;
  if not exists (select 1 from billing.linked_plants(p_account)) then return false; end if;
  -- inside a link, plants are locked already: giving would lock the chosen ones out of order. The
  -- account is read right after, and that starts it
  if p_linking and exists (select 1 from billing.seats se where se.account = p_account and se.closed_at is null) then return false; end if;
  begin
    given := billing.given_plan(p_account, 'give', billing.given_end(p_account, l.months, p_at), l.places,
                                'sign-up link', false, p_at, 'plan_link');
  exception when sqlstate '22023' then
    update billing.plan_links set start_error = sqlerrm where id = l.id and start_error is distinct from sqlerrm;
    return false;
  end;
  update billing.plan_links set started_at = p_at, grant_id = (given->>'grant')::uuid, start_error = null where id = l.id;
  return true;
end $function$;
