CREATE OR REPLACE FUNCTION billing.plan_link_token(p_id uuid)
 RETURNS text
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare k text := (select decrypted_secret from vault.decrypted_secrets where name = 'plan_link_key');
begin
  if coalesce(k, '') = '' then raise exception 'plan_link_key is missing'; end if;
  return translate(encode(extensions.hmac(p_id::text, k, 'sha256'), 'base64'), '+/=', '-_');
end $function$;
