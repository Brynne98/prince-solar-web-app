CREATE OR REPLACE FUNCTION billing.end_sub(p_sub uuid, p_ended_at timestamp with time zone, p_reason text, p_at timestamp with time zone, p_actor text, p_bump boolean DEFAULT true)
 RETURNS void
 LANGUAGE plpgsql
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare s billing.subscriptions;
begin
  -- a yearly plan ended early by hand (DEPLOY.md, SOLAR-831): the refund of the unused full months less
  -- one is recorded first, so both emails can say so; none owed (under two full months left): none needed
  if p_reason = 'ended_early' then
    -- locked: a payment settling now can't change the plan between this check and the end
    select * into s from billing.subscriptions where id = p_sub and status in ('active', 'past_due') for update;
    if found and s.interval = 'year'
       -- two calendar months in the account's time zone: 31 Dec to 28 Feb is two
       and (select (p_ended_at at time zone x.z) + interval '2 months' <= (s.period_end at time zone x.z)
              from (select coalesce(a.time_zone, m.default_time_zone) z from billing.accounts a
                      join billing.markets m on m.code = a.market where a.id = s.account) x)
       and billing.final_year_refund(p_sub, p_ended_at) is null then
      raise exception 'end_sub: record the refund for the unused months first (record_refund_event), then end the plan';
    end if;
  end if;
  update billing.subscriptions set status = 'ended', ended_at = p_ended_at, past_due_since = null, version = version + 1
   where id = p_sub and status in ('active', 'past_due') returning * into s;
  if not found then return; end if;
  -- money taken back stays owed when the plan ends (B19)
  update billing.invoices set status = 'void' where subscription = p_sub and status = 'open' and kind <> 'owed';
  if p_bump then perform billing.bump(s.account); end if;
  perform billing.log_event(s.account, p_at, p_actor, 'plan_ended', null,
                            jsonb_build_object('sub', p_sub, 'ended_at', p_ended_at), p_reason);
end $function$;
