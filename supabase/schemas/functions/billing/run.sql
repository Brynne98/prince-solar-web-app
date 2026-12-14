CREATE OR REPLACE FUNCTION billing.run(p_at timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'billing', 'pg_temp'
AS $function$
begin
  return billing.run_batch(p_at, false);
end $function$;
