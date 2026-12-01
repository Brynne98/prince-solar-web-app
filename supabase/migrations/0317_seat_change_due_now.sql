-- ============================================================================
-- 0317 — a seat change makes the plant's state due at once (SOLAR-738).
--
-- plants.bump (every seat or login change: choose, switch, remove login, renewal drop) raised
-- plants.plants.version but left plants.now.due_at alone, so a plant just chosen read Paused
-- until its old due time: up to 4 min on +test4, 1 Dec. Now it also pulls due_at to now(), and
-- plants.now_due_run builds it at the next minute. Grants unchanged (create or replace keeps them).
-- ============================================================================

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
;
