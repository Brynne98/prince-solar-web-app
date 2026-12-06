CREATE OR REPLACE FUNCTION plants.shown_parts(p_total double precision, p_w double precision[])
 RETURNS double precision[]
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO ''
AS $function$
  -- SOLAR-715: p_total as shown (plants.shown_kwh) shared out by the weights p_w, in the steps it is
  -- shown in (0.1 kWh, 1 kWh from 1,000, 100 kWh from 10,000), each step left over going to the part
  -- that lost most to rounding (the earlier on a tie), so the parts as shown add up to the total as
  -- shown. A weight null or below 0 counts 0. All 0: one part is the total, a total of 0 is 0 each,
  -- else null (nothing to share by). A total null: null.
  with t as (select round((plants.shown_kwh(greatest(p_total, 0)) * 10)::numeric) as tt where p_total is not null),
  s as (select t.tt, case when t.tt >= 100000 then 1000 when t.tt >= 10000 then 10 else 1 end as st from t),
  w as (select i, greatest(coalesce(p_w[i], 0), 0)::numeric as w from generate_subscripts(p_w, 1) i),
  q as (select w.i, s.tt * w.w / nullif(sum(w.w) over (), 0) / s.st as q, s.st, s.tt from w, s),
  y as (select q.i, floor(q.q) as b, q.q - floor(q.q) as fr, q.st, q.tt from q where q.q is not null),
  z as (select y.i, (y.b + case when row_number() over (order by y.fr desc, y.i) <= y.tt / y.st - sum(y.b) over () then 1 else 0 end) * y.st as v from y)
  select case when not exists (select 1 from t) then null
              when exists (select 1 from z) then array(select (z.v / 10)::float8 from z order by z.i)
              when (select t.tt from t) = 0 and array_length(p_w, 1) > 0 then array_fill(0::float8, array[array_length(p_w, 1)])
              when array_length(p_w, 1) = 1 then array[(select (t.tt / 10)::float8 from t)] end
$function$;
