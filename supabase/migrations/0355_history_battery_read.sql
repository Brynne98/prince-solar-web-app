-- SOLAR-787: history minutes take SunSynk's own battery power (web host P-bat) where every
-- inverter has it. Where one has none (official host, or a day older than the web host keeps)
-- the battery is still worked out as pv + grid - load, which counts the inverter's own losses
-- as charging; those minutes are now marked: agg_minute.batt_calc = true. Null everywhere else
-- (poller rows, the plant feed, rows banked before this). Adding a nullable column rewrites no row.
--   public.q_insert_recovered: writes batt_calc from the row (true only).
-- Going back: q_insert_recovered in its last migration; drop the column.

begin;
set local lock_timeout = '5s';

alter table public.agg_minute add column if not exists batt_calc boolean;
comment on column public.agg_minute.batt_calc is
  'true: batt_w worked out from the balance (pv + grid - load) on a history-filled minute, not read (SOLAR-787)';

CREATE OR REPLACE FUNCTION public.q_insert_recovered(p_plant bigint, p_rows jsonb, p_source text DEFAULT 'plantfeed'::text)
 RETURNS integer
 LANGUAGE plpgsql
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare n integer;
begin
  if p_source not in ('plantfeed', 'invhistory') then
    raise exception 'q_insert_recovered: unknown source %', p_source;
  end if;
  with ins as (
    insert into public.agg_minute (plant_id, ts, pv_w, load_w, batt_w, grid_w, soc, source, batt_calc)
    select p_plant, (r->>'ts')::bigint,
           nullif(r->>'pv_w','')::integer,   nullif(r->>'load_w','')::integer,
           nullif(r->>'batt_w','')::integer, nullif(r->>'grid_w','')::integer,
           nullif(r->>'soc','')::integer,    p_source,
           case when (r->>'batt_calc')::boolean then true end
      from jsonb_array_elements(p_rows) r
    on conflict (plant_id, ts) do update
      set pv_w = excluded.pv_w, load_w = excluded.load_w, batt_w = excluded.batt_w,
          grid_w = excluded.grid_w, soc = excluded.soc, source = excluded.source,
          batt_calc = excluded.batt_calc
      where agg_minute.source = 'poller_partial'
    returning 1)
  select count(*) into n from ins;
  return n;
end $function$;

commit;
