CREATE OR REPLACE FUNCTION public.plant_bootstrap_kick(p_plant bigint)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  acc uuid;
begin
  if not exists (select 1 from pg_extension where extname = 'pg_net') then
    raise notice 'pg_net not enabled here - not kicking bootstrap for plant %', p_plant;
    return;
  end if;
  -- the 60 days and the kWh totals are History's queue now (SOLAR-686 H1): taken within a minute
  select account_id into acc from plants.user_plants where plant_id = p_plant limit 1;
  if acc is not null then
    -- through call_fn like every cron call: answered at once, 5 s at most in pg_net's queue (SOLAR-690)
    perform private.call_fn('poll', jsonb_build_object('account', acc));
  end if;
end $function$;
