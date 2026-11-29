CREATE OR REPLACE FUNCTION billing.outbox_on_sub()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'billing', 'pg_temp'
AS $function$
begin
  if new.status = 'ended' and old.status is distinct from 'ended' then
    -- keyed and stamped with this ending, so a plan brought back that ends again has its own email
    perform billing.outbox_put(new.account, 'plan_ended', null, new.id::text,
      'plan_ended:' || new.id || ':' || (extract(epoch from new.ended_at) * 1000)::bigint,
      greatest(new.ended_at, now()), null, now(), new.ended_at);
  end if;
  return null;
end $function$;
