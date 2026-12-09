CREATE OR REPLACE FUNCTION public.api_alerts_mark()
 RETURNS text
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- SOLAR-867: what the bell's two lists (api_alerts, api_notifications) are made of, in one short
  -- mark, sent with the minute's api_overview and with api_alerts: the app asks the lists only when
  -- it moved. A new row, a row read, a row skipped, a plant renamed or a plant gone each move it
  select count(*) || ':' || coalesce(max(q.id), 0) || ':' || count(q.read_at) || ':'
         || count(*) filter (where q.status = 'skipped') || ':'
         || md5(coalesce(string_agg(distinct pu.plant_id || '=' || coalesce(pu.plant_name, ''), ','), ''))
    from public.email_queue q
    join plants.user_plants pu on pu.user_id = q.user_id and pu.plant_id = q.plant_id
   where q.user_id = auth.uid() and private.is_alert(q.kind)
     and q.plant_id in (select public.my_plant_ids());
$function$;
