CREATE OR REPLACE FUNCTION billing.plan_link_unseal(p_sealed text, p_user uuid)
 RETURNS text
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare id uuid;
begin
  if octet_length(p_sealed) <> 80 or p_sealed !~ '^[0-9a-f-]{36}\.[A-Za-z0-9_-]{43}$' then return null; end if;
  begin id := left(p_sealed, 36)::uuid; exception when others then return null; end;
  if billing.plan_link_seal(id, (select u.email from auth.users u where u.id = p_user and u.email_confirmed_at is not null)) is distinct from p_sealed then return null; end if;
  return billing.plan_link_token(id);
end $function$;
