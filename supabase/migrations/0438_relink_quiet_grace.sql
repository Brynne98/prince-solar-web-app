-- SOLAR-902: a refused login sends only its own alerts. On 10 Dec (538820) the login came back at
-- 16:11 UTC, the master inverter read at 16:12, and at 16:13 email_sweep raised "Inverter quiet" for
-- the slave (it uploads every 5 min; last upload 10:55, from before the refusal), then "Inverter back"
-- 3 s later. The plant's "reconnected" reason, which private.readings_said_elsewhere honours, ends at
-- the first reading. Now the no-readings check (plant and inverter, both through this function) also
-- waits 60 min (plants.quiet's window) after a login on the plant came back. A gap that starts after
-- the reconnect can't reach 60 min inside that window, so only the refused time is muted; an inverter
-- still quiet then alerts at reconnect + 60 min. No stale set, so no "back" either.
-- Going back: the function as 0294 left it.

begin;
set local lock_timeout = '5s';

CREATE OR REPLACE FUNCTION private.readings_said_elsewhere(p_plant bigint)
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  -- A6 (SOLAR-682): "readings stopped" is not sent while the plant's stored reason (SOLAR-705 R3)
  -- is one with its own message (plant gone, login refused, reconnected, brand down) or ours to fix
  select exists (select 1 from plants.now n where n.plant = p_plant
                  and n.answer->>'reason' in ('plant_gone', 'login_refused', 'reconnected', 'brand_down', 'our_side'))
      -- SOLAR-902: nor for 60 min (plants.quiet's window) after a login on the plant came back.
      -- "reconnected" ends at the first reading, but a slave inverter uploads every 5 min, so its
      -- gap from the refused time would still read as quiet. A gap that starts after the reconnect
      -- can't reach 60 min inside this window. While refused, email_sweep checks only plants a
      -- login that answers now reads.
      or exists (select 1 from plants.logins_back(now() - interval '60 minutes') l
                   join plants.list_info lp on lp.login = l.login
                  where lp.plant = p_plant and lp.gone_at is null)
$function$;

commit;
