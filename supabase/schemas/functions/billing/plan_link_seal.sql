CREATE OR REPLACE FUNCTION billing.plan_link_seal(p_id uuid, p_email text)
 RETURNS text
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare k text := (select decrypted_secret from vault.decrypted_secrets where name = 'plan_link_key');
begin
  if coalesce(k, '') = '' then raise exception 'plan_link_key is missing'; end if;
  return p_id || '.' || translate(encode(extensions.hmac('seal|' || p_id || '|' || lower(btrim(p_email)), k, 'sha256'), 'base64'), '+/=', '-_');
end $function$;
