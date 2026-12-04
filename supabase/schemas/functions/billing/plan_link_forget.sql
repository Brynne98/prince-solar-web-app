CREATE OR REPLACE FUNCTION billing.plan_link_forget()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  update billing.plan_links set name = null, claimed_by = null
   where id in (select id from billing.plan_links where claimed_by = old.id
                   or grant_id in (select g.id from billing.grants g where g.account = old.id) order by id for update)
     and claimed_by = old.id;
  return old;
end $function$;
