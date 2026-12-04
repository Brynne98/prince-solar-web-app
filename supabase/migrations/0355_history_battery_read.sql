-- SOLAR-787: history minutes take SunSynk's own battery power (web host P-bat) where every
-- inverter has it. Where one has none (official host, or a day older than the web host keeps)
-- the battery is still worked out as pv + grid - load, which counts the inverter's own losses
-- as charging; those minutes are now marked: agg_minute.batt_calc = true. Null everywhere else
-- (poller rows, the plant feed, rows banked before this). Adding a nullable column rewrites no row.
--   public.q_insert_recovered: writes batt_calc from the row (true only).
-- The same web-host call now also brings battery temperature and volts, grid L1 volts, the relay
-- status and the Import / Export kWh counters, banked per inverter in public.inverter_history
-- (new nullable columns; public.q_insert_inverter_history writes them). Raw only: the 31-day
-- rollup does not keep them yet (SOLAR-790's blocks will).
-- Going back: both functions in their last migration; drop the columns.

begin;
set local lock_timeout = '5s';

alter table public.agg_minute add column if not exists batt_calc boolean;
comment on column public.agg_minute.batt_calc is
  'true: batt_w worked out from the balance (pv + grid - load) on a history-filled minute, not read (SOLAR-787)';
alter table public.inverter_history
  add column if not exists batt_c real, add column if not exists batt_v real, add column if not exists grid_v real,
  add column if not exists relay smallint, add column if not exists import_kwh real, add column if not exists export_kwh real;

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

CREATE OR REPLACE FUNCTION public.q_insert_inverter_history(p_plant bigint, p_sn text, p_rows jsonb)
 RETURNS integer
 LANGUAGE plpgsql
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare n integer;
begin
  with src as (
    -- one row per ts (ON CONFLICT cannot touch a row twice); duplicates merge per field
    select (r->>'ts')::bigint                  as ts,
           max(nullif(r->>'ac', '')::real)    as ac_c,
           max(nullif(r->>'dc', '')::real)    as dc_c,
           max(nullif(r->>'vac', '')::real)   as vac_v,
           max(nullif(r->>'fac', '')::real)   as fac_hz,
           max(nullif(r->>'gfac', '')::real)  as grid_fac_hz,
           -- the web host's day call only (SOLAR-787)
           max(nullif(r->>'bt', '')::real)    as batt_c,
           max(nullif(r->>'bv', '')::real)    as batt_v,
           max(nullif(r->>'gv', '')::real)    as grid_v,
           max(nullif(r->>'relay', '')::real)::smallint as relay,
           max(nullif(r->>'imp', '')::real)   as import_kwh,
           max(nullif(r->>'exp', '')::real)   as export_kwh
      from jsonb_array_elements(p_rows) r
     where (r->>'ts') ~ '^\d+$'
     group by 1
  ),
  ins as (
    insert into public.inverter_history as h (plant_id, sn, ts, ac_c, dc_c, vac_v, fac_hz, grid_fac_hz,
                                              batt_c, batt_v, grid_v, relay, import_kwh, export_kwh)
    select p_plant, p_sn, ts, ac_c, dc_c, vac_v, fac_hz, grid_fac_hz, batt_c, batt_v, grid_v, relay, import_kwh, export_kwh from src
    on conflict (sn, ts) do update
      set ac_c        = coalesce(excluded.ac_c,        h.ac_c),
          dc_c        = coalesce(excluded.dc_c,        h.dc_c),
          vac_v       = coalesce(excluded.vac_v,       h.vac_v),
          fac_hz      = coalesce(excluded.fac_hz,      h.fac_hz),
          grid_fac_hz = coalesce(excluded.grid_fac_hz, h.grid_fac_hz),
          batt_c      = coalesce(excluded.batt_c,      h.batt_c),
          batt_v      = coalesce(excluded.batt_v,      h.batt_v),
          grid_v      = coalesce(excluded.grid_v,      h.grid_v),
          relay       = coalesce(excluded.relay,       h.relay),
          import_kwh  = coalesce(excluded.import_kwh,  h.import_kwh),
          export_kwh  = coalesce(excluded.export_kwh,  h.export_kwh),
          plant_id    = excluded.plant_id
      where (h.plant_id, h.ac_c, h.dc_c, h.vac_v, h.fac_hz, h.grid_fac_hz, h.batt_c, h.batt_v, h.grid_v, h.relay, h.import_kwh, h.export_kwh)
            is distinct from
            (excluded.plant_id,
             coalesce(excluded.ac_c,        h.ac_c),
             coalesce(excluded.dc_c,        h.dc_c),
             coalesce(excluded.vac_v,       h.vac_v),
             coalesce(excluded.fac_hz,      h.fac_hz),
             coalesce(excluded.grid_fac_hz, h.grid_fac_hz),
             coalesce(excluded.batt_c,      h.batt_c),
             coalesce(excluded.batt_v,      h.batt_v),
             coalesce(excluded.grid_v,      h.grid_v),
             coalesce(excluded.relay,       h.relay),
             coalesce(excluded.import_kwh,  h.import_kwh),
             coalesce(excluded.export_kwh,  h.export_kwh))
    returning 1)
  select count(*) into n from ins;
  return n;
end $function$;

commit;
