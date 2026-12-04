-- Day totals back to the plant's first month (Brynne, 5 Dec 2026). A full totals step fetched the
-- brand's day rows for the last 6 months only, so a plant linked with years behind it had no day rows
-- before them, and the Year trend had no matching days. Now a full step also asks every older month
-- with no day row yet, back to the first month with solar, newest first, within its 17 calls; the
-- rest waits 5 minutes for the next step (history/totals.ts).
--   history.day_months (new): the first month, the months holding day rows, and whether the recent
--     months were fetched within the hour (the step before did them).
--   public.history_jobs: 'day_months'.
-- No stored row changes. Going back: history_jobs in its last migration; drop history.day_months.

begin;
set local lock_timeout = '5s';

CREATE OR REPLACE FUNCTION history.day_months(p_plant bigint, p_at timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- what a full totals step needs to go on from where the last one stopped (day rows back to the
  -- plant's first month): the first month with solar in the brand's month rows, the months that
  -- hold day rows, and whether the recent months were fetched in the last hour (a step before this
  -- one did them)
  select jsonb_build_object(
    'first', (select min(e.period) from public.plant_energy e where e.plant_id = p_plant and e.bucket = 'month' and e.pv_kwh > 0),
    'have', coalesce((select jsonb_agg(distinct date_trunc('month', e.period)::date) from public.plant_energy e
                       where e.plant_id = p_plant and e.bucket = 'day'), '[]'::jsonb),
    'fresh', coalesce((select min(e.synced_at) > p_at - interval '1 hour' from public.plant_energy e
                        where e.plant_id = p_plant and e.bucket = 'day'
                          and e.period >= (date_trunc('month', p_at at time zone plants.tz(p_plant)) - interval '5 months')::date), false))
$function$;
revoke all on function history.day_months(bigint, timestamp with time zone) from public, anon, authenticated;

CREATE OR REPLACE FUNCTION public.history_jobs(p_cmd text, p_args jsonb DEFAULT '{}'::jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  return case p_cmd
    when 'take'      then history.take(coalesce((p_args->>'shard')::int, 0), coalesce((p_args->>'shards')::int, 1))
    when 'renew'     then to_jsonb(history.renew(p_args->>'step', (p_args->>'id')::bigint, (p_args->>'claim')::uuid))
    when 'done'      then history.step_done(p_args->>'step', (p_args->>'id')::bigint, (p_args->>'claim')::uuid,
                                            p_args->>'result', p_args->>'note', now(), (p_args->>'calls')::int)
    when 'next'      then to_jsonb(history.next_due())
    when 'missing'   then coalesce((select jsonb_agg(m.ts order by m.ts) from history.missing((p_args->>'id')::bigint) m), '[]')
    when 'minutes'   then to_jsonb(history.bank_minutes((p_args->>'id')::bigint, (p_args->>'claim')::uuid, p_args->'rows', p_args->>'source'))
    when 'extras'    then to_jsonb(history.bank_extras(p_args->>'step', (p_args->>'id')::bigint, (p_args->>'claim')::uuid,
                                                       p_args->>'sn', p_args->'rows'))
    when 'totals'    then to_jsonb(history.bank_totals((p_args->>'id')::bigint, (p_args->>'claim')::uuid, p_args->'rows'))
    when 'has_extras' then to_jsonb(history.has_extras((p_args->>'plant')::bigint, (p_args->>'day')::date))
    when 'check'     then history.check_queue()
    when 'day_months' then history.day_months((p_args->>'plant')::bigint)
    when 'totals_now' then to_jsonb(history.totals_now((p_args->>'plant')::bigint))
    when 'trim_plants' then coalesce((select jsonb_agg(p.id order by p.id) from plants.plant_info p), '[]')
    when 'stuck'     then history.stuck()
    when 'loading'   then to_jsonb(exists (select 1 from history.imports i where i.plant = (p_args->>'plant')::bigint and i.status = 'open'))
    else null
  end;
end $function$;

commit;
