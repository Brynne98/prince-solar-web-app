CREATE OR REPLACE FUNCTION billing.free_ends(p_account uuid, p_at timestamp with time zone, p_st billing.status DEFAULT NULL::billing.status, OUT until timestamp with time zone, OUT days integer)
 RETURNS record
 LANGUAGE plpgsql
 STABLE
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare
  st billing.status := coalesce(p_st, billing.account_status(p_account, p_at));
begin
  -- SOLAR-794: the one rule for the free plan's end notice, on the screen (screen_state), its email
  -- (outbox_sweep) and the email's check before it goes (outbox_guard): a free plan running (active,
  -- no paid plan) with no plan booked after it. until: its end; days: 2 in its last 2 days, 14 in
  -- its last 14, else null. Both null when there is none
  if st.state is distinct from 'active' or st.sub is not null or (billing.booked_sub(p_account, p_at)).id is not null then return; end if;
  until := billing.free_until(p_account, p_at);
  days := case when until - p_at <= interval '2 days' then 2 when until - p_at <= interval '14 days' then 14 end;
end $function$;
