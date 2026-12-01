CREATE OR REPLACE FUNCTION plants.bump(p_plants bigint[])
 RETURNS void
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- locks in id order first, as billing.lock_plants does: never a deadlock with a save (R19)
  select null from (select p.id from plants.plants p where p.id = any (coalesce(p_plants, '{}')) order by p.id for update) x;
  update plants.plants set version = version + 1 where id = any (coalesce(p_plants, '{}'));
  -- a seat or login changed: the plant's state (Paused, Live) is due at the next minute's build,
  -- not at its old due time (SOLAR-738)
  update plants.now set due_at = least(due_at, now()) where plant = any (coalesce(p_plants, '{}'))
$function$;
