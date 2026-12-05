CREATE OR REPLACE FUNCTION private.hold_s(p_plant bigint, p_to bigint, p_source text DEFAULT 'live'::text)
 RETURNS TABLE(sn text, hold_s integer)
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
-- Each inverter's hold as of p_to (the one rule, private.upload_hold): what every reader that turns
-- rows into time uses. For now (p_to in the last 10 minutes) as stored (plants.inverter_holds,
-- refreshed hourly, or by the poll while not yet learned; 360 s before the first); for a past
-- window worked out as of then, so a logger that changed its pace is judged by the pace it had.
-- p_source: 'live' for the poller's readings, 'history' for the brand's history samples.
begin
  if p_to >= extract(epoch from now())::bigint - 600 then
    return query
      select s.sn, coalesce(case when p_source = 'history' then h.history_s else h.live_s end, 360)::integer
        from (select i.sn from plants.inverter_info i where i.plant_id = p_plant
              union select x.sn from plants.inverter_holds x where x.plant_id = p_plant) s
        left join plants.inverter_holds h on h.plant_id = p_plant and h.sn = s.sn;
  else
    return query select u.sn, u.hold_s from private.upload_hold(p_plant, p_to, p_source) u;
  end if;
end $function$;
