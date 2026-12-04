CREATE OR REPLACE FUNCTION public.api_plan_link_seal(p_token text, p_email text)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare l billing.plan_links;
begin
  if current_setting('request.method', true) in ('GET', 'HEAD') then raise exception 'post only' using errcode = 'PT405'; end if;
  if p_email is null or char_length(p_email) not between 3 and 320 then return null; end if;
  l := billing.plan_link_find(p_token);
  if l.id is null or billing.plan_link_status(l) <> 'open' then return null; end if;
  return billing.plan_link_seal(l.id, p_email);
end $function$;
