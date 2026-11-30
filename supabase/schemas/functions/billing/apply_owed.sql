CREATE OR REPLACE FUNCTION billing.apply_owed(p_inv billing.invoices, p_paid timestamp with time zone, p_made timestamp with time zone, p_revive boolean)
 RETURNS void
 LANGUAGE plpgsql
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare s billing.subscriptions;
begin
  select * into s from billing.subscriptions where id = p_inv.subscription for update;
  if s.id is null or s.status = 'active' or (s.status = 'ended' and not p_revive) then return; end if;
  -- paid after day 15 (the job not run yet): kept, but the plan ends as if the job had run first
  if s.status = 'past_due' and p_made > billing.sub_cutoff(s.id) then return; end if;
  -- the plan runs again only when nothing else of it is unpaid: no other money taken back (nor
  -- one paid only after day 15), no renewal fallen due. Else it stays past due in the same window.
  if s.period_end <= p_paid or exists (select 1 from billing.invoices x where x.account = p_inv.account and x.kind = 'owed'
                                         and x.id <> p_inv.id and (x.status = 'open' or x.paid_at > billing.sub_cutoff(s.id))) then
    return;
  end if;
  update billing.subscriptions set status = 'active', past_due_since = null, ended_at = null, version = version + 1
   where id = s.id;
end $function$;
