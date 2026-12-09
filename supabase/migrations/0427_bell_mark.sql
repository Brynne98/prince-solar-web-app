-- SOLAR-867 (post-0501 item 4): the bell asked api_notifications and api_alerts every minute from
-- every open app (each reads the user's 30 days of alert rows, api_alerts also every user's
-- "back" rows). api_alerts_mark is the short mark of those rows: the app's minute asks it, and the
-- full lists come on the first load, a plant switch, coming back, every 5th minute, the bell's
-- open, and when the mark changes.
begin;

CREATE OR REPLACE FUNCTION public.api_alerts_mark()
 RETURNS text
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- SOLAR-867: what the bell's two lists (api_alerts, api_notifications) are made of, in one short
  -- mark: the app asks this each minute and the lists only when it changes. A new row, a row read,
  -- a row skipped, a plant renamed or a plant gone each change it
  select count(*) || ':' || coalesce(max(q.id), 0) || ':' || count(q.read_at) || ':'
         || count(*) filter (where q.status = 'skipped') || ':'
         || md5(coalesce(string_agg(distinct pu.plant_id || '=' || coalesce(pu.plant_name, ''), ','), ''))
    from public.email_queue q
    join plants.user_plants pu on pu.user_id = q.user_id and pu.plant_id = q.plant_id
   where q.user_id = auth.uid() and private.is_alert(q.kind)
     and q.plant_id in (select public.my_plant_ids());
$function$;
revoke all on function public.api_alerts_mark() from public, anon;
grant execute on function public.api_alerts_mark() to authenticated, service_role;

commit;
