CREATE OR REPLACE FUNCTION private.string_daily_sweep()
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  r record; h jsonb; strs jsonb; t0 bigint; n int := 0;
begin
  -- SOLAR-805: the daily string check mailed, once per plant per local day, at its first night
  -- minute (plants.now's night), on the whole day's figures: the app's rule (plants.string_health,
  -- plants.string_check). Every string flagged (made nothing, or under two thirds of its usual share)
  -- in one 'string_low' email, less any string mailed as stopped that day or stopped still: one alarm
  -- per problem (SOLAR-711). private.string_daily marks the plant checked, alert or not.
  for r in
    select n.plant, (n.answer->>'day')::date as day, plants.tz(n.plant) as tz
      from plants.now n
     where n.answer->>'night' = 'true' and n.answer->>'day' is not null
       and not exists (select 1 from private.string_daily d where d.plant_id = n.plant and d.day = (n.answer->>'day')::date)
       and exists (select 1 from billing.seats se
                    where se.plant = n.plant and se.chosen_at <= now() and (se.closed_at is null or se.closed_at > now()))
  loop
    insert into private.string_daily (plant_id, day) values (r.plant, r.day) on conflict do nothing;
    if not found then continue; end if;
    h := plants.string_health(r.plant);
    if h->>'check' <> 'alert' or h->>'day' <> r.day::text then continue; end if;
    t0 := public.day_start_epoch_tz(r.day, r.tz);
    select jsonb_agg(jsonb_build_object(
             'string', 'String ' || (s.v->>'no'),
             'inverter', coalesce(nullif(m.alias, ''), 'Inverter ' || (i.v->>'sn')),
             'kind', s.v->>'alert',
             'kwh', round((s.v->>'todayKwh')::numeric, 1),
             'usualKwh', round((s.v->>'usualKwh')::numeric, 1))
           order by m.ord nulls last, i.v->>'sn', (s.v->>'no')::int)
      into strs
      from jsonb_array_elements(h->'inverters') i(v)
      cross join lateral jsonb_array_elements(i.v->'strings') s(v)
      left join plants.meta_info m on m.sn = i.v->>'sn'
     where s.v->>'alert' is not null
       and not exists (select 1 from private.string_alert_state a
                        where a.plant_id = r.plant and a.sn = i.v->>'sn' and a.no = (s.v->>'no')::int
                          and (a.dead or a.dead_since >= t0));
    if strs is null then continue; end if;
    perform private.email_enqueue_plant(r.plant, 'string_low', 'string_low:' || r.plant || ':' || r.day,
      jsonb_build_object('day', r.day, 'strings', strs));
    n := n + 1;
  end loop;
  -- kept ~40 days: a day's mark is only asked on that day
  delete from private.string_daily where day < current_date - 40;
  return n;
end $function$;
