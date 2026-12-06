CREATE OR REPLACE FUNCTION billing.plan_link_shown(p_link billing.plan_links, p_at timestamp with time zone DEFAULT clock_timestamp())
 RETURNS text
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- SOLAR-777: a link's status as the person opening it is told it. A link that ended because the
  -- account that claimed it paid or was given a plan was used, not cancelled: its owner goes on to
  -- the app, anyone else reads "This link has been used". Admin keeps billing.plan_link_status
  select case when (p_link).cancelled_at is not null and (p_link).claimed_at is not null
                   and (p_link).cancel_reason in ('paid', 'given') then 'used'
              else billing.plan_link_status(p_link, p_at) end
$function$;
