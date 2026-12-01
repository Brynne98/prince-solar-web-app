CREATE OR REPLACE FUNCTION plants.day_split(p_raw double precision[], p_tot double precision[], p_batt boolean, p_grid boolean)
 RETURNS double precision[]
 LANGUAGE plpgsql
 IMMUTABLE
 SET search_path TO ''
AS $function$
declare
  f double precision[] := p_raw;
  sets int[][] := array[[1, 2, 3], [1, 4, 6], [6, 7, 0], [3, 5, 0], [2, 7, 0], [4, 5, 0]];
  tt double precision[] := array[null, null, null, null, null, null]::double precision[];
  s int; k int; sm double precision;
begin
  for k in 1 .. 7 loop
    f[k] := greatest(0, coalesce(f[k], 0));
    if (not p_batt and k in (2, 4, 5, 7)) or (not p_grid and k in (3, 5, 6, 7)) then f[k] := 0; end if;
  end loop;
  for s in 1 .. 6 loop
    if p_tot[s] is not null and p_tot[s] >= 0 then
      tt[s] := round(p_tot[s]::numeric, 1);
      if tt[s] >= 1000 then tt[s] := round(tt[s]::numeric, -1); end if;
    end if;
  end loop;
  for n in 1 .. 6 loop
    for s in 1 .. 6 loop
      continue when tt[s] is null;
      sm := 0;
      for k in 1 .. 3 loop if sets[s][k] > 0 then sm := sm + f[sets[s][k]]; end if; end loop;
      if sm > tt[s] then
        for k in 1 .. 3 loop if sets[s][k] > 0 then f[sets[s][k]] := f[sets[s][k]] * tt[s] / sm; end if; end loop;
      end if;
    end loop;
  end loop;
  return f;
end $function$;
