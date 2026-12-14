CREATE OR REPLACE FUNCTION billing.save_method(p_account uuid, p_tx jsonb, p_at timestamp with time zone)
 RETURNS uuid
 LANGUAGE plpgsql
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare
  au jsonb := p_tx->'authorization';
  pm_id uuid;
begin
  -- Decline before touching either the current card or another owner's metadata.
  if p_account is null or au->'reusable' is distinct from 'true'::jsonb
     or jsonb_typeof(au->'authorization_code') is distinct from 'string'
     or au->>'authorization_code' !~ '^[^[:space:]]+$' then return null; end if;
  insert into billing.payment_methods (account, provider, customer_code, auth_ref, auth_email, reusable, signature,
                                       card_type, last4, exp_month, exp_year, active, disabled_reason, created_at)
  values (p_account, 'paystack', p_tx->'customer'->>'customer_code', au->>'authorization_code', p_tx->'customer'->>'email',
          true, au->>'signature', btrim(au->>'card_type'), au->>'last4',
          case when au->>'exp_month' ~ '^(0?[1-9]|1[0-2])$' then (au->>'exp_month')::smallint end,
          case when au->>'exp_year' ~ '^[0-9]{4}$' then (au->>'exp_year')::smallint end, false, 'replaced', p_at)
  on conflict (provider, auth_ref) do update
     set auth_email = coalesce(excluded.auth_email, payment_methods.auth_email),
         customer_code = coalesce(excluded.customer_code, payment_methods.customer_code)
   where payment_methods.account = excluded.account and payment_methods.reusable
  returning payment_methods.id into pm_id;
  if pm_id is null then return null; end if;
  update billing.payment_methods set active = false, disabled_reason = 'replaced'
   where account = p_account and active and id <> pm_id;
  update billing.payment_methods set active = true, disabled_reason = null,
         activated_at = case when active then activated_at else p_at end
   where id = pm_id and account = p_account;
  return pm_id;
end $function$;
