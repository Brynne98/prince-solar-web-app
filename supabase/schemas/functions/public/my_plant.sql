CREATE OR REPLACE FUNCTION public.my_plant(p_plant bigint DEFAULT NULL::bigint)
 RETURNS bigint
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare v bigint;
begin
  -- The server (service_role, or no API request at all) has already decided
  -- which plant it is working on: trust it. auth.role() is null only off the API.
  -- SOLAR-425 review: a call through the API with no token runs as anon or authenticated and has
  -- no auth.role(): only a session that is neither is the server's
  if p_plant is not null and (auth.role() = 'service_role'
       or auth.role() is null and coalesce(nullif(current_setting('role', true), 'none'), '') not in ('anon', 'authenticated')) then
    return p_plant;
  end if;
  if p_plant is null then
    select min(x) into v from public.my_plant_ids() x;
    if v is null then
      raise exception 'no plant linked to this user' using errcode = 'P0002';
    end if;
    return v;
  end if;
  if p_plant in (select public.my_plant_ids()) then
    return p_plant;
  end if;
  -- an admin reads another person's plant (SOLAR-425); every caller of my_plant only reads
  if exists (select 1 from private.admin_view_plants(p_plant)) then
    return p_plant;
  end if;
  raise exception 'plant % is not linked to this user', p_plant using errcode = '42501';
end $function$;
