CREATE OR REPLACE FUNCTION plants.trend_slices(p_plant bigint, p_at timestamp with time zone, p_tr jsonb, p_lo bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare tz text := plants.tz(p_plant);
begin
  -- D4: what each trend (p_tr: plants.now_base's) compares with on its matching day, up to as far into
  -- that day as p_at is into today (p_lo): {cut, mat: pv, load, imp}, or {none}. Every known inverter
  -- needs 90% of the minutes, its own plus the brand's refilled ones, from the minute rows or, where
  -- they are gone (kept 31 days), the five-minute rows (SOLAR-708); the finished days before it need
  -- figures too. No such day before (31 Oct has no 31 Sep): 'why' tells the card's (?) (SOLAR-713)
  return (
    select jsonb_object_agg(t.key, case
             when t.value->>'pa' is null then jsonb_build_object('none', true, 'why', 'no-day')
             when (t.value->>'ok')::boolean and (select coalesce(bool_and(c.n >= 0.9 * ((x.cut - x.lo) / 60 + 1)), false) from plants.slice_coverage(p_plant, x.lo, x.cut) c)
               then jsonb_build_object('cut', x.cut, 'mat', (select jsonb_build_array(e.pv, e.load, e.imp) from plants.slice_energy(p_plant, x.lo, x.cut) e))
             else jsonb_build_object('none', true) end)
      from jsonb_each(p_tr) t
      cross join lateral (select (t.value->>'pa')::date as pa) d
      cross join lateral (select y.lo, least(y.lo + extract(epoch from p_at)::bigint - p_lo, y.hi - 1) as cut   -- never past the matching day's end (a day 23 h long at a clock change)
                            from (select public.day_start_epoch_tz(d.pa, tz) as lo, public.day_start_epoch_tz(d.pa + 1, tz) as hi) y) x);
end $function$;
