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
           max(nullif(r->>'exp', '')::real)   as export_kwh,
           -- the day step's power samples, in the brand's own sign (SOLAR-790): the blocks are built from them
           max(nullif(r->>'pv', '')::real)    as pv_w,
           max(nullif(r->>'load', '')::real)  as load_w,
           max(nullif(r->>'grid', '')::real)  as grid_w,
           max(nullif(r->>'batt', '')::real)  as batt_w,
           max(nullif(r->>'soc', '')::real)   as soc
      from jsonb_array_elements(p_rows) r
     where (r->>'ts') ~ '^\d+$'
     group by 1
  ),
  ins as (
    insert into public.inverter_history as h (plant_id, sn, ts, ac_c, dc_c, vac_v, fac_hz, grid_fac_hz,
                                              batt_c, batt_v, grid_v, relay, import_kwh, export_kwh,
                                              pv_w, load_w, grid_w, batt_w, soc)
    select p_plant, p_sn, ts, ac_c, dc_c, vac_v, fac_hz, grid_fac_hz, batt_c, batt_v, grid_v, relay, import_kwh, export_kwh,
           pv_w, load_w, grid_w, batt_w, soc from src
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
          pv_w        = coalesce(excluded.pv_w,        h.pv_w),
          load_w      = coalesce(excluded.load_w,      h.load_w),
          grid_w      = coalesce(excluded.grid_w,      h.grid_w),
          batt_w      = coalesce(excluded.batt_w,      h.batt_w),
          soc         = coalesce(excluded.soc,         h.soc),
          plant_id    = excluded.plant_id
      where (h.plant_id, h.ac_c, h.dc_c, h.vac_v, h.fac_hz, h.grid_fac_hz, h.batt_c, h.batt_v, h.grid_v, h.relay, h.import_kwh, h.export_kwh,
             h.pv_w, h.load_w, h.grid_w, h.batt_w, h.soc)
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
             coalesce(excluded.export_kwh,  h.export_kwh),
             coalesce(excluded.pv_w,        h.pv_w),
             coalesce(excluded.load_w,      h.load_w),
             coalesce(excluded.grid_w,      h.grid_w),
             coalesce(excluded.batt_w,      h.batt_w),
             coalesce(excluded.soc,         h.soc))
    returning 1)
  select count(*) into n from ins;
  return n;
end $function$;
