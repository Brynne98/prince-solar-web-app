CREATE OR REPLACE FUNCTION history.bank_totals(p_id bigint, p_claim uuid, p_rows jsonb, p_months jsonb DEFAULT '{}'::jsonb, p_at timestamp with time zone DEFAULT now())
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
 SET lock_timeout TO '1s'
 SET statement_timeout TO '10s'
AS $function$
declare pl bigint := history.held('totals', p_id, p_claim, p_at); v bigint; n integer := 0;
begin
  v := (select t.version from history.totals t where t.plant = p_id);
  if jsonb_array_length(coalesce(p_rows, '[]')) > 0 then
    n := public.q_upsert_plant_energy_v2(pl, v, p_rows, p_at);
  end if;
  -- each finished month whose days a full step asked ({"YYYY-MM": days back}; the nightly refresh
  -- sends none): one more fetch (history.month_held)
  insert into history.month_fetches as f (plant_id, month, days, tries, fetched_at)
  select pl, (m.key || '-01')::date, m.value::int, 1, p_at
    from jsonb_each_text(coalesce(p_months, '{}')) m
   where m.key ~ '^\d{4}-\d{2}$' and m.value ~ '^\d+$'
     and (m.key || '-01')::date < date_trunc('month', p_at at time zone plants.tz(pl))::date
  on conflict (plant_id, month) do update
     set days = greatest(f.days, excluded.days), tries = least(f.tries + 1, 32767), fetched_at = excluded.fetched_at;
  return n;
end $function$;
