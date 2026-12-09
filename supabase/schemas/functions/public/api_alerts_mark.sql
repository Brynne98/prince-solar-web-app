CREATE OR REPLACE FUNCTION public.api_alerts_mark()
 RETURNS text
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- SOLAR-867: what the bell's two lists (api_alerts, api_notifications) are made of, in one short
  -- mark, sent with the minute's api_overview and with api_alerts: the app asks the lists only when
  -- it moved. The fingerprint of every field the list draws from, row by row, over the list's own
  -- 30 days: a row added, read, skipped, edited, deleted or aged out, a plant renamed or gone each move it.
  -- A login's stop/back rows group across any age (api_alerts' grp): those kinds are all in, flagged in or
  -- out of the 30 days
  select md5(coalesce(string_agg(jsonb_build_array(q.id, q.read_at is not null, q.status, q.kind, q.key,
                                   q.pair_key, q.created_at, q.data, pu.plant_name,
                                   q.created_at >= now() - interval '30 days')::text, ',' order by q.id), ''))
    from public.email_queue q
    join plants.user_plants pu on pu.user_id = q.user_id and pu.plant_id = q.plant_id
   where q.user_id = auth.uid() and private.is_alert(q.kind)
     and (q.created_at >= now() - interval '30 days' or q.kind in ('needs_relink', 'relinked'))
     and q.plant_id in (select public.my_plant_ids());
$function$;
