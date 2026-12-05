CREATE OR REPLACE FUNCTION plants.day_shares(p_flows jsonb, p_tot jsonb, p_batt boolean, p_grid boolean)
 RETURNS jsonb
 LANGUAGE plpgsql
 IMMUTABLE
 SET search_path TO ''
AS $function$
-- SOLAR-800: Where it went on every card, as shown (was the app's dayShares, SOLAR-714). p_flows: the
-- day's seven flows (pvHome, pvBatt, pvGrid, battHome, battGrid, gridHome, gridBatt; null: none);
-- p_tot: its totals (pv, load, imp, exp, chg, dischg; a missing or null one: the card's rows' sum).
-- Each flow is rounded once, at the coarsest step any card shows it at (0.1 kWh, 1 kWh from 1,000,
-- 0.1 MWh from 10,000, as energyParts, SOLAR-794), so the same flow reads the same on Solar, Home and Grid and
-- the rows as shown add up. A card's rows never pass its total: what rounded up most gives a step
-- back (the flows in doubles, as the app had them, so a near tie goes the same way). The rest of a
-- total is a Not measured row. A row that rounds to 0.0 is left out: Battery rows with no battery,
-- Grid rows with no grid (their flows count 0).
-- Returns { total: {solar, home, grid, out}, solar, home, grid, out: [[name, kWh], ...] }.
declare
  keys text[] := array['pvHome', 'pvBatt', 'pvGrid', 'battHome', 'battGrid', 'gridHome', 'gridBatt'];
  -- solar, home, grid, out, chg, dischg: the total each card has, its flows, and their row names
  cards text[] := array['solar', 'home', 'grid', 'out', '', ''];
  tkey text[] := array['pv', 'load', 'imp', 'exp', 'chg', 'dischg'];
  ks int[] := array[[1, 2, 3], [1, 4, 6], [6, 7, 0], [3, 5, 0], [2, 7, 0], [4, 5, 0]];
  nm text[] := array[['Home', 'Battery', 'Grid'], ['Solar', 'Battery', 'Grid'], ['Home', 'Battery', ''],
                     ['Solar', 'Battery', ''], ['', '', ''], ['', '', '']];
  f double precision[] := array_fill(0::float8, array[7]);
  g bigint[] := array_fill(0::bigint, array[7]);
  st bigint[] := array_fill(1::bigint, array[7]);
  tt bigint[] := array_fill(null::bigint, array[6]);
  c int; j int; k int; n int; best int; extra bigint; sm bigint; v numeric; over boolean := true;
  rows jsonb; tots jsonb := '{}'; out jsonb := '{}';
begin
  for k in 1 .. 7 loop
    if not (p_batt is false and keys[k] ~* 'batt') and not (p_grid is false and keys[k] ~* 'grid') then
      f[k] := greatest(0, coalesce((p_flows->>keys[k])::float8, 0));
    end if;
  end loop;
  -- each total as shown, in tenths: 0.1 kWh, whole from 1,000 kWh, 0.1 MWh from 10,000 (SOLAR-794)
  for c in 1 .. 6 loop
    -- a total below 0 is none, as the app had it (its rows' sum; Sol)
    v := (p_tot->>tkey[c])::numeric;
    if v >= 0 then
      tt[c] := round(v * 10);
      if tt[c] >= 10000 then tt[c] := round(tt[c] / 10.0) * 10; end if;
      if tt[c] >= 100000 then tt[c] := round(tt[c] / 1000.0) * 1000; end if;
    end if;
  end loop;
  for k in 1 .. 7 loop
    for c in 1 .. 6 loop
      if tt[c] is not null and k = any(ks[c:c][1:3]) then
        st[k] := greatest(st[k], case when tt[c] >= 100000 then 1000 when tt[c] >= 10000 then 10 else 1 end);
      end if;
    end loop;
    g[k] := round(round((f[k] * 10)::numeric) / st[k]) * st[k];
  end loop;
  -- a card's rows above its total: the flow that rounded up most gives a step back, until none is over
  n := 0;
  while over and n < 50 loop
    over := false; n := n + 1;
    for c in 1 .. 6 loop
      continue when tt[c] is null;
      sm := 0;
      for j in 1 .. 3 loop if ks[c][j] > 0 then sm := sm + g[ks[c][j]]; end if; end loop;
      extra := sm - tt[c];
      while extra > 0 loop
        best := null;
        for j in 1 .. 3 loop
          k := ks[c][j];
          continue when k = 0 or g[k] <= 0;
          if best is null or g[k]::float8 - f[k] * 10 > g[best]::float8 - f[best] * 10 then best := k; end if;
        end loop;
        exit when best is null;
        g[best] := g[best] - st[best]; extra := extra - st[best]; over := true;
      end loop;
    end loop;
  end loop;
  for c in 1 .. 4 loop
    rows := '[]'; sm := 0;
    for j in 1 .. 3 loop
      k := ks[c][j];
      continue when k = 0;
      sm := sm + g[k];
      -- a row shows only once it holds something: 0.0 kWh is said better by its absence
      continue when g[k] = 0;
      rows := rows || jsonb_build_array(jsonb_build_array(nm[c][j], (g[k]::numeric / 10)::float8));
    end loop;
    tots := tots || jsonb_build_object(cards[c], (coalesce(tt[c], sm)::numeric / 10)::float8);
    if coalesce(tt[c], sm) > sm then
      rows := rows || jsonb_build_array(jsonb_build_array('Not measured', ((tt[c] - sm)::numeric / 10)::float8));
    end if;
    out := out || jsonb_build_object(cards[c], rows);
  end loop;
  return out || jsonb_build_object('total', tots);
end $function$;
