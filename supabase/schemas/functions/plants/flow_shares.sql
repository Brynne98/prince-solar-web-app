CREATE OR REPLACE FUNCTION plants.flow_shares(p_live jsonb, p_batt boolean, p_grid boolean, p_grid_off boolean, p_dir text)
 RETURNS jsonb
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO ''
AS $function$
  -- SOLAR-885: Power flow's two share bars, now (was the app's, flow.jsx): where solar is going (sun:
  -- home, battery, grid) and where the home's power is coming from (home: solar, battery, grid).
  -- The battery counts only while discharging (home) or charging (sun), the grid only while it
  -- imports (home) or exports (sun) and is not off; solar gives the home whatever is left, never more
  -- than it makes, and when the readings add up to more than solar made all three shrink alike
  -- (SOLAR-55). Each part above 0 W gets a whole %, rounded down, the missing points to the largest
  -- remainders (ties: the first), so the shown parts total 100 (SOLAR-57); no watt cut, however
  -- small the part (SOLAR-906). Under a millionth of a watt is float8 leftover from the
  -- subtractions (10.3 - 10 - 0.3), not power. [[key, %], ...] in order.
  with w as (
    select greatest(0, coalesce((p_live->>'pv')::float8, 0)) as pv, coalesce((p_live->>'load')::float8, 0) as load,
           coalesce(abs((p_live->>'batt')::float8), 0) as batt,
           case when p_grid and p_grid_off then 0 else coalesce((p_live->>'grid')::float8, 0) end as grid),
  f as (
    select w.pv, w.load,
           case when p_batt and p_dir = 'discharging' then w.batt else 0 end as batt_in,
           case when p_grid and w.grid > 0 then w.grid else 0 end as grid_in,
           case when p_batt and p_dir = 'charging' then w.batt else 0 end as sun_batt,
           case when w.grid < 0 then -w.grid else 0 end as grid_out
      from w),
  g as (
    select f.*, greatest(0, f.load - f.batt_in - f.grid_in) as sun_home from f),
  s as (
    select g.*, case when g.sun_home + g.sun_batt + g.grid_out > g.pv then g.pv / (g.sun_home + g.sun_batt + g.grid_out) else 1 end as k from g),
  parts as (
    select 'sun' as bar, x.i, x.key, x.v from s, lateral (values (1, 'home', s.sun_home * s.k), (2, 'battery', s.sun_batt * s.k), (3, 'grid', s.grid_out * s.k)) x(i, key, v)
    union all
    select 'home', x.i, x.key, x.v from s, lateral (values (1, 'solar', greatest(0, least(s.pv, s.load - s.batt_in - s.grid_in))), (2, 'battery', s.batt_in), (3, 'grid', s.grid_in)) x(i, key, v)),
  shown as (
    select p.bar, p.i, p.key, p.v / sum(p.v) over (partition by p.bar) * 100 as ex from parts p where p.v > 1e-6),
  dn as (
    select d.*, floor(d.ex) as fl, 100 - sum(floor(d.ex)) over (partition by d.bar) as lft,
           row_number() over (partition by d.bar order by d.ex - floor(d.ex) desc, d.i) as rk
      from shown d)
  select jsonb_build_object(
    'sun', coalesce((select jsonb_agg(jsonb_build_array(dn.key, (dn.fl + case when dn.rk <= dn.lft then 1 else 0 end)::int) order by dn.i) from dn where dn.bar = 'sun'), '[]'::jsonb),
    'home', coalesce((select jsonb_agg(jsonb_build_array(dn.key, (dn.fl + case when dn.rk <= dn.lft then 1 else 0 end)::int) order by dn.i) from dn where dn.bar = 'home'), '[]'::jsonb));
$function$;
