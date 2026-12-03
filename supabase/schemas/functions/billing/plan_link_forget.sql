CREATE OR REPLACE FUNCTION billing.plan_link_forget()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  update billing.plan_links set name = null, claimed_by = null where claimed_by = old.id;
  return old;
end $function$;
