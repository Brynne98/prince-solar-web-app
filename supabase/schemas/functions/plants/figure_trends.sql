CREATE OR REPLACE FUNCTION plants.figure_trends(p_cur double precision[], p_prv double precision[], p_rate double precision)
 RETURNS jsonb
 LANGUAGE plpgsql
 IMMUTABLE
 SET search_path TO ''
AS $function$
declare
  c double precision[] := array[plants.shown_kwh(p_cur[1]), plants.shown_kwh(p_cur[2]), plants.shown_kwh(p_cur[3])];
  p double precision[] := array[plants.shown_kwh(p_prv[1]), plants.shown_kwh(p_prv[2]), plants.shown_kwh(p_prv[3])];
  rc record := plants.day_ratios(c[2], c[3], p_rate);
  rp record := plants.day_ratios(p[2], p[3], p_rate);
begin
  return jsonb_build_object(
    'pv', plants.now_change(c[1], p[1]),
    'load', plants.now_change(c[2], p[2]),
    'imp', plants.now_change(c[3], p[3]),
    'saved', case when p_rate > 0 then plants.now_change(rc.saved, rp.saved) end,
    'independence', case when rc.independence is not null and rp.independence is not null
                         then jsonb_build_object('as', 'pct', 'pct', rc.independence - rp.independence, 'prev', rp.independence) end);
end $function$;
