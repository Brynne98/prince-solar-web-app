CREATE OR REPLACE FUNCTION plants.spans_seen(p_plant bigint, p_sn text, p_from bigint, p_last bigint)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
-- SOLAR-790: evidence of one inverter on a plant from p_from to p_last (epoch s) into its spans
-- (plants.inverter_spans, read by plants.block_inverters). Times are kept as the start of their
-- 5-minute block. A span within 2 days of the evidence, either side, takes it in (two such spans
-- become one); with none, a new span starts.
declare
  f bigint := p_from - p_from % 300;
  l bigint := p_last - p_last % 300;
  nf bigint; nl bigint;
begin
  if p_plant is null or coalesce(p_sn, '') = '' or p_from is null or p_last is null or l < f then return; end if;
  -- nothing new (most polls: a block the span already holds)
  if exists (select 1 from plants.inverter_spans s
              where s.plant_id = p_plant and s.sn = p_sn and s.from_ts <= f and s.last_ts >= l) then
    return;
  end if;
  perform pg_advisory_xact_lock(hashtext('plants.inverter_spans'), hashtext(p_plant::text || '/' || p_sn));
  with gone as (
    delete from plants.inverter_spans s
     where s.plant_id = p_plant and s.sn = p_sn
       and s.from_ts <= l + 2 * 86400 and s.last_ts >= f - 2 * 86400
    returning s.from_ts, s.last_ts)
  select least(f, min(g.from_ts)), greatest(l, max(g.last_ts)) into nf, nl from gone g;
  insert into plants.inverter_spans (plant_id, sn, from_ts, last_ts) values (p_plant, p_sn, nf, nl);
end $function$;
