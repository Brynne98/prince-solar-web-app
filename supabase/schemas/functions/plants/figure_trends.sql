CREATE OR REPLACE FUNCTION plants.figure_trends(p_cur double precision[], p_prv double precision[], p_rate double precision, p_rate_exp double precision DEFAULT NULL::double precision)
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
  -- SOLAR-884: Exported (p_cur[4], p_prv[4]) as shown, and Earned from it at the export rate
  ec double precision := plants.shown_kwh(p_cur[4]);
  ep double precision := plants.shown_kwh(p_prv[4]);
begin
  return jsonb_build_object(
    'pv', plants.now_change(c[1], p[1]),
    'load', plants.now_change(c[2], p[2]),
    'imp', plants.now_change(c[3], p[3]),
    'exp', case when ec is not null and ep is not null then plants.now_change(ec, ep) end,
    -- Earned: as Saved, the % from the kWh (the rate cancels), the amount and earlier figure the rand shown
    'earned', case when p_rate_exp > 0 and ec is not null and ep is not null then plants.now_change(ec, ep)
        || jsonb_build_object('delta', round((plants.shown_money(ec * p_rate_exp) - plants.shown_money(ep * p_rate_exp))::numeric, 2),
                              'prev', round(plants.shown_money(ep * p_rate_exp)::numeric, 2), 'kwh', round((ec - ep)::numeric, 1)) end,
    -- Saved: the % (and whether it shows as one) from those kWh, before the rand are rounded: the rate
    -- is the same on both sides, so it cancels, and with no grid use it is Home's. The amount and the
    -- earlier figure: the rand shown (SOLAR-754). kwh: their change, 0 when nothing changed at all
    'saved', case when p_rate > 0 then plants.now_change(sc, sp)
        || jsonb_build_object('delta', round((rc.saved - rp.saved)::numeric, 2), 'prev', round(rp.saved::numeric, 2),
                              'kwh', round((sc - sp)::numeric, 1)) end,
    -- Independence: the change of the one-decimal % shown, printed to one decimal (dp; SOLAR-794)
    'independence', case when rc.independence is not null and rp.independence is not null
                         then jsonb_build_object('as', 'pct', 'pct', round((rc.independence - rp.independence)::numeric, 1), 'dp', 1,
                                                 'prev', rp.independence) end);
end $function$;
