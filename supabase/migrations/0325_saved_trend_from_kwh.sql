-- ============================================================================
-- 0325 — Saved's trend % from the shown kWh, not its whole rand (SOLAR-754).
--
-- plants.figure_trends compared Saved after plants.day_ratios rounds it to whole rand (R 100 from
-- R 10,000), so with no grid use it could differ from Home's % by 1 or more (495944, 2 Dec 15:06:
-- Home 37.5%, Saved 37.0%) and go over to an amount at 200% when Home did not. Its % and that
-- switch now come from the kWh the grid did not supply, as shown; one rate on both sides cancels.
-- The amount and the earlier figure stay whole rand. Home, Made, Imported and Independence are
-- unchanged. Grants unchanged (create or replace keeps them). Nothing stored: plants.now takes it
-- at each plant's next 5-minute trend.
-- ============================================================================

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
  -- the kWh the grid did not supply, as day_ratios counts them; to 0.1, as the binary difference of
  -- two shown kWh is not exact (1.2 - 1.0)
  sc double precision := round(greatest(coalesce(c[2], 0) - coalesce(c[3], 0), 0)::numeric, 1)::float8;
  sp double precision := round(greatest(coalesce(p[2], 0) - coalesce(p[3], 0), 0)::numeric, 1)::float8;
begin
  return jsonb_build_object(
    'pv', plants.now_change(c[1], p[1]),
    'load', plants.now_change(c[2], p[2]),
    'imp', plants.now_change(c[3], p[3]),
    -- Saved: the % (and whether it shows as one) from those kWh, before the rand are rounded: the rate
    -- is the same on both sides, so it cancels, and with no grid use it is Home's. The amount and the
    -- earlier figure: the rand shown (SOLAR-754). kwh: their change, 0 when nothing changed at all
    'saved', case when p_rate > 0 then plants.now_change(sc, sp)
        || jsonb_build_object('delta', round((rc.saved - rp.saved)::numeric, 2), 'prev', round(rp.saved::numeric, 2),
                              'kwh', round((sc - sp)::numeric, 1)) end,
    'independence', case when rc.independence is not null and rp.independence is not null
                         then jsonb_build_object('as', 'pct', 'pct', rc.independence - rp.independence, 'prev', rp.independence) end);
end $function$;
