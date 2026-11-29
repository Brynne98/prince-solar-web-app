CREATE OR REPLACE FUNCTION public.plant_config_grid_answer()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
begin
  if auth.uid() is not null and new.has_grid is not null then
    new.features_source := 'user';
    new.features_updated_at := now();
  end if;
  return new;
end $function$;
