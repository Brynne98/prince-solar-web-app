CREATE OR REPLACE FUNCTION private.admin_note(p_action text, p_target uuid, p_detail jsonb DEFAULT '{}'::jsonb)
 RETURNS void
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
  insert into private.admin_actions (actor, action, target, detail) values (auth.uid(), p_action, p_target, coalesce(p_detail, '{}'))
$function$;
