CREATE OR REPLACE FUNCTION plants.period_figures(p_plant bigint, p_from date, p_to date)
 RETURNS TABLE(pv double precision, load double precision, imp double precision, exp double precision, chg double precision, dischg double precision, f double precision[], n integer)
 LANGUAGE sql
 STABLE
AS $function$
  -- SOLAR-715: the one sum of a plant's days (plants.day_energy), from p_from to p_to. f: the seven
  -- flows (pv_home, pv_batt, pv_grid, batt_home, batt_grid, grid_home, grid_batt); n: days covered.
  -- Taken into the callers' queries, as plants.block_sums is.
  -- SOLAR-790 (audit item 3): a whole calendar month in the span that has the brand's month row and
  -- a day without figures counts its month row instead of its days (no flows: the row has none), so
  -- the app's week to lifetime (plants.now_base) and the emails' spans are one figure.
  with mon as (
    select pe.period as a, (pe.period + interval '1 month')::date as z, pe.pv_kwh as pv, coalesce(pe.load_kwh, 0) as load,
           coalesce(pe.imp_kwh, 0) as imp, coalesce(pe.exp_kwh, 0) as exp, coalesce(pe.chg_kwh, 0) as chg,
           coalesce(pe.dischg_kwh, 0) as dischg
      from public.plant_energy pe
     where pe.plant_id = p_plant and pe.bucket = 'month' and pe.pv_kwh is not null
       and pe.period >= p_from and (pe.period + interval '1 month')::date - 1 <= p_to
       and (select count(*) from plants.day_energy e
             where e.plant_id = p_plant and e.day >= pe.period and e.day < (pe.period + interval '1 month')::date
               and e.pv is not null) < (pe.period + interval '1 month')::date - pe.period),
  dy as (
    select e.* from plants.day_energy e
     where e.plant_id = p_plant and e.day between p_from and p_to
       and not exists (select 1 from mon m where e.day >= m.a and e.day < m.z))
  select coalesce(d.pv, 0) + coalesce(m.pv, 0), coalesce(d.load, 0) + coalesce(m.load, 0),
         coalesce(d.imp, 0) + coalesce(m.imp, 0), coalesce(d.exp, 0) + coalesce(m.exp, 0),
         coalesce(d.chg, 0) + coalesce(m.chg, 0), coalesce(d.dischg, 0) + coalesce(m.dischg, 0),
         d.f, d.n + coalesce(m.n, 0)
    from (select sum(e.pv) as pv, sum(e.load) as load, sum(e.imp) as imp, sum(e.exp) as exp, sum(e.chg) as chg, sum(e.dischg) as dischg,
                 array[coalesce(sum(e.pv_home), 0), coalesce(sum(e.pv_batt), 0), coalesce(sum(e.pv_grid), 0),
                       coalesce(sum(e.batt_home), 0), coalesce(sum(e.batt_grid), 0), coalesce(sum(e.grid_home), 0),
                       coalesce(sum(e.grid_batt), 0)]::double precision[] as f,
                 (count(*) filter (where e.pv is not null))::int as n
            from dy e) d,
         (select sum(x.pv) as pv, sum(x.load) as load, sum(x.imp) as imp, sum(x.exp) as exp, sum(x.chg) as chg,
                 sum(x.dischg) as dischg, sum(x.z - x.a)::int as n
            from mon x) m
$function$;
