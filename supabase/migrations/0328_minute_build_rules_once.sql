-- SOLAR-747: the minute build's rules each written once, and the midnight sums cheaper. The figures
-- are the same; scripts/figures-same.mjs compares the whole answers of the old and new functions.
--   plants.past_days      the past days and which rows are out of date: day_energy_run,
--                         day_rows_ready and now_save ask it (plants.day_final: the brand's row is finished)
--   plants.minute_sums    a plant's minutes to kWh: now_build, day_figures, slice_energy
--   plants.period_figures the days' sum, taken into the query that asks; now_base is set-based
--   plants.now_save       the day a build is in, after the lock and the clamp; now_build is given it
--   plants.now_build      newday and again: what makes today's sums and flows again
--   plants.trend_slices   what the trends compare with; the job reads it before the plant's lock
--   plants.now_banked     minutes banked behind the kept sums (history.bank_minutes asks it)
--   plants.shown_kwh, shown_money  no search_path: taken into the expressions that use them (80 a build)
-- Dropped: plants.now_due (plants.now_due_run is the job; nothing called it), period_figures' count
-- of days with data, now_figures' stand-ins for a missing base.

drop function plants.now_due(integer);
drop function plants.period_figures(bigint, date, date);
drop function plants.now_figures(bigint, timestamptz, jsonb, jsonb, jsonb, double precision[]);
drop function plants.now_build(bigint, plants.now, timestamptz, boolean, boolean);

CREATE OR REPLACE FUNCTION plants.shown_kwh(p double precision)
 RETURNS double precision
 LANGUAGE sql
 IMMUTABLE
AS $function$
  -- to 0.1 first, then to 10 kWh, as energyParts does: 1004.95 is 1005.0, so 1,010 (1.01 MWh)
  select case when abs(round(p::numeric, 1)) >= 1000 then round(round(p::numeric, 1), -1) else round(p::numeric, 1) end::float8
$function$;

CREATE OR REPLACE FUNCTION plants.shown_money(p double precision)
 RETURNS double precision
 LANGUAGE sql
 IMMUTABLE
AS $function$
  select case when abs(p) >= 10000 then round(p::numeric, -2) else round(p::numeric) end::float8
$function$;

CREATE OR REPLACE FUNCTION plants.minute_sums(p_plant bigint, p_from bigint, p_to bigint, p_kept jsonb DEFAULT NULL::jsonb)
 RETURNS TABLE(k bigint, pv double precision, load double precision, imp double precision, exp double precision, chg double precision, dischg double precision)
 LANGUAGE sql
 STABLE
AS $function$
  -- SOLAR-747: the one sum of a plant's minutes, p_from up to p_to, on top of sums kept before
  -- (p_kept, the same names). Watt-minutes: / 60000 for kWh. k: how many minutes; null sums: none.
  -- No search_path and no security definer, so the callers' queries take it in (it is planned once, there)
  select coalesce(sum(x.k), 0)::bigint, sum(x.pv), sum(x.load), sum(x.imp), sum(x.exp), sum(x.chg), sum(x.dischg)
    from (select 1 as k, a.pv_w::double precision as pv, a.load_w::double precision as load, greatest(a.grid_w, 0)::double precision as imp,
                 greatest(-a.grid_w, 0)::double precision as exp, greatest(a.batt_w, 0)::double precision as chg, greatest(-a.batt_w, 0)::double precision as dischg
            from public.agg_minute a where a.plant_id = p_plant and a.ts >= p_from and a.ts < p_to
          union all
          select (p_kept->>'k')::int, (p_kept->>'pv')::float8, (p_kept->>'load')::float8, (p_kept->>'imp')::float8,
                 (p_kept->>'exp')::float8, (p_kept->>'chg')::float8, (p_kept->>'dischg')::float8 where p_kept is not null) x
$function$;

CREATE OR REPLACE FUNCTION plants.day_final(p_synced timestamp with time zone, p_ended timestamp with time zone)
 RETURNS boolean
 LANGUAGE sql
 IMMUTABLE
AS $function$
  -- the brand's day row is the finished day's: synced after the day ended
  select coalesce(p_synced >= p_ended, false)
$function$;

CREATE OR REPLACE FUNCTION plants.past_days(p_plant bigint DEFAULT NULL::bigint, p_day date DEFAULT NULL::date, p_at timestamp with time zone DEFAULT now())
 RETURNS TABLE(plant bigint, day date, minutes boolean, ready boolean, due boolean)
 LANGUAGE sql
 STABLE
AS $function$
  -- SOLAR-747: the plants' days before today, from the first data on (or the one day p_day), and what plants.day_energy has for each. Taken into the callers' queries, as plants.minute_sums is.
  --   minutes  the day has minute rows
  --   ready    its row holds the day's last uploads: the brand's finished row, or built 15 min after
  --            the day ended, with no finished row newer than its copy; or the day has no data
  --   due      it has no row, or an out-of-date one, and the plant's history is not being deleted
  with pl as materialized (
    select p.id, z.tz, (p_at at time zone z.tz)::date as today, h.batt, h.grid,
           exists (select 1 from private.history_delete_queue q where q.plant_id = p.id) as deleting,
           least((select min(pe.period) from public.plant_energy pe where pe.plant_id = p.id and pe.bucket = 'day'),
                 (select (to_timestamp(min(f.ts)) at time zone z.tz)::date from public.agg_5m f where f.plant_id = p.id),
                 (select (to_timestamp(min(a.ts)) at time zone z.tz)::date from public.agg_minute a where a.plant_id = p.id)) as first
      from plants.plants p cross join lateral (select plants.tz(p.id) as tz) z cross join lateral plants.day_has(p.id) h
     where p_plant is null or p.id = p_plant)
  select pl.id, c.day, m.any,
         (coalesce(d.final or d.built_at >= c.ended + interval '15 minutes', false)
          and not coalesce(plants.day_final(b.synced_at, c.ended) and b.synced_at is distinct from d.src_synced, false))
         or (b.period is null and not m.any),
         not pl.deleting and (d.plant_id is null or d.has_batt <> pl.batt or d.has_grid <> pl.grid
         -- yesterday's last minutes land after midnight; a day leaving the fortnight loses its minute totals
         or (not d.final and c.day in (pl.today - 1, pl.today - 15) and d.built_at < p_at - interval '1 hour')
         -- yesterday's row built at midnight (plants.now_save) again once its last uploads are in (SOLAR-715)
         or (not d.final and c.day = pl.today - 1 and d.built_at < c.ended + interval '15 minutes' and p_at >= c.ended + interval '15 minutes')
         -- the brand's day row changed, or became finished (a nightly sync re-stamps rows it did not change)
         or (b.period is not null and (d.src_synced is null
              or (d.final and row(b.pv_kwh, b.load_kwh, b.imp_kwh, b.exp_kwh, b.chg_kwh, b.dischg_kwh) is distinct from row(d.pv, d.load, d.imp, d.exp, d.chg, d.dischg))
              or (not d.final and plants.day_final(b.synced_at, c.ended))))
         -- built under another battery sign decision, which may have turned its minutes round (SOLAR-737)
         or d.sign_at is distinct from (select pc.batt_sign_updated_at from public.plant_config pc where pc.plant_id = pl.id)
         or exists (select 1 from history.days h where h.plant = pl.id and h.day = c.day and h.kind = 'minutes'
                       and h.status <> 'queued' and h.closed_at > coalesce(d.src_refill, '-infinity')))
    from pl
    cross join lateral generate_series(coalesce(p_day, pl.first), coalesce(p_day, pl.today - 1), interval '1 day') g
    cross join lateral (select g::date as day, public.day_start_epoch_tz(g::date + 1, pl.tz) as hi) x
    cross join lateral (select x.day, to_timestamp(x.hi) as ended) c
    left join plants.day_energy d on d.plant_id = pl.id and d.day = c.day
    left join public.plant_energy b on b.plant_id = pl.id and b.bucket = 'day' and b.period = c.day and b.pv_kwh is not null
    cross join lateral (select exists (select 1 from public.agg_minute a where a.plant_id = pl.id
                                          and a.ts >= public.day_start_epoch_tz(c.day, pl.tz) and a.ts < x.hi) as any) m
$function$;

CREATE OR REPLACE FUNCTION plants.period_figures(p_plant bigint, p_from date, p_to date)
 RETURNS TABLE(pv double precision, load double precision, imp double precision, exp double precision, chg double precision, dischg double precision, f double precision[], n integer)
 LANGUAGE sql
 STABLE
AS $function$
  -- SOLAR-715: the one sum of a plant's days (plants.day_energy), from p_from to p_to. f: the seven
  -- flows (pv_home, pv_batt, pv_grid, batt_home, batt_grid, grid_home, grid_batt); n: days with
  -- figures. Taken into the callers' queries, as plants.minute_sums is
  select coalesce(sum(e.pv), 0), coalesce(sum(e.load), 0), coalesce(sum(e.imp), 0), coalesce(sum(e.exp), 0),
         coalesce(sum(e.chg), 0), coalesce(sum(e.dischg), 0),
         array[coalesce(sum(e.pv_home), 0), coalesce(sum(e.pv_batt), 0), coalesce(sum(e.pv_grid), 0),
               coalesce(sum(e.batt_home), 0), coalesce(sum(e.batt_grid), 0), coalesce(sum(e.grid_home), 0),
               coalesce(sum(e.grid_batt), 0)]::double precision[],
         (count(*) filter (where e.pv is not null))::int
    from plants.day_energy e
   where e.plant_id = p_plant and e.day between p_from and p_to
$function$;

CREATE OR REPLACE FUNCTION plants.base_version(p_plant bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  -- what plants.now_base was built from (SOLAR-715): the day rows (the sum of their build times,
  -- so a row rebuilt with an older stamp than the newest still counts; count) and the brand's
  -- month rows (each one's sync time, SOLAR-753). Any change builds the base again.
  return jsonb_build_array(
    (select sum(extract(epoch from e.built_at)) from plants.day_energy e where e.plant_id = p_plant),
    (select count(*) from plants.day_energy e where e.plant_id = p_plant),
    (select md5(string_agg(pe.period::text || extract(epoch from pe.synced_at), ',' order by pe.period))
       from public.plant_energy pe where pe.plant_id = p_plant and pe.bucket = 'month'));
end $function$;

CREATE OR REPLACE FUNCTION plants.day_flows_raw(p_plant bigint, p_day date)
 RETURNS double precision[]
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  -- null: no minutes that day (plpgsql: the plan is kept between calls)
  return (select case when count(*) > 0 then array[coalesce(sum(f.pv_home), 0), coalesce(sum(f.pv_batt), 0), coalesce(sum(f.pv_grid), 0),
               coalesce(sum(f.batt_home), 0), coalesce(sum(f.batt_grid), 0), coalesce(sum(f.grid_home), 0),
               coalesce(sum(f.grid_batt), 0)]::double precision[] end
    from public.q_day_agg(p_plant, p_day, null) q
    cross join lateral (select greatest(0, coalesce(q.pv_w, 0))::float8 as pv, greatest(0, coalesce(q.load_w, 0))::float8 as load,
                               greatest(0, coalesce(q.batt_w, 0))::float8 as chg, greatest(0, -coalesce(q.batt_w, 0))::float8 as dis,
                               greatest(0, coalesce(q.grid_w, 0))::float8 as imp, greatest(0, -coalesce(q.grid_w, 0))::float8 as exp) v
    cross join lateral (select least(v.pv, v.load) as ph) a
    cross join lateral (select least(v.pv - a.ph, v.chg) as pb, least(v.load - a.ph, v.dis) as bh) b
    cross join lateral (select least(v.load - a.ph - b.bh, v.imp) as gh, least(v.pv - a.ph - b.pb, v.exp) as pg) c
    cross join lateral (select a.ph / 12000.0 as pv_home, b.pb / 12000.0 as pv_batt, c.pg / 12000.0 as pv_grid,
                               b.bh / 12000.0 as batt_home, least(v.dis - b.bh, v.exp - c.pg) / 12000.0 as batt_grid,
                               c.gh / 12000.0 as grid_home, greatest(0, least(v.imp - c.gh, v.chg - b.pb)) / 12000.0 as grid_batt) f);
end $function$;

CREATE OR REPLACE FUNCTION plants.day_figures(p_plant bigint, p_day date)
 RETURNS plants.day_energy
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  r plants.day_energy;
  b public.plant_energy;
  h record;
  f double precision[];
  tz text := plants.tz(p_plant);
begin
  r.plant_id := p_plant; r.day := p_day; r.built_at := now();
  -- the battery sign decision the minutes below were saved under, read before them: a decision
  -- that commits while they are read leaves a stamp that differs, and the day is built again (SOLAR-737)
  r.sign_at := (select pc.batt_sign_updated_at from public.plant_config pc where pc.plant_id = p_plant);
  r.src_refill := (select max(x.closed_at) from history.days x where x.plant = p_plant and x.day = p_day and x.kind = 'minutes' and x.status <> 'queued');
  -- the brand's finished day row (synced after the day ended); else, within the fortnight before
  -- today, the minute rows' totals; else none
  select * into b from public.plant_energy pe where pe.plant_id = p_plant and pe.bucket = 'day' and pe.period = p_day and pe.pv_kwh is not null;
  r.src_synced := b.synced_at;
  r.final := plants.day_final(b.synced_at, to_timestamp(public.day_start_epoch_tz(p_day + 1, tz)));
  if r.final then
    r.pv := b.pv_kwh; r.load := b.load_kwh; r.imp := b.imp_kwh; r.exp := b.exp_kwh; r.chg := b.chg_kwh; r.dischg := b.dischg_kwh;
  elsif p_day >= (now() at time zone tz)::date - 14 then
    select s.pv::numeric / 60000.0, s.load::numeric / 60000.0, s.imp::numeric / 60000.0,
           s.exp::numeric / 60000.0, s.chg::numeric / 60000.0, s.dischg::numeric / 60000.0
      into r.pv, r.load, r.imp, r.exp, r.chg, r.dischg
      from plants.minute_sums(p_plant, public.day_start_epoch_tz(p_day, tz), public.day_start_epoch_tz(p_day + 1, tz)) s;
  end if;
  select * into h from plants.day_has(p_plant);
  r.has_batt := h.batt; r.has_grid := h.grid;
  f := plants.day_flows_raw(p_plant, p_day);
  r.measured := f is not null;
  f := plants.day_split(f, array[r.pv, r.load, r.imp, r.exp, r.chg, r.dischg], h.batt, h.grid);
  r.pv_home := f[1]; r.pv_batt := f[2]; r.pv_grid := f[3]; r.batt_home := f[4]; r.batt_grid := f[5];
  r.grid_home := f[6]; r.grid_batt := f[7];
  r.independence := (plants.day_ratios(r.load, r.imp, null)).independence;
  return r;
end $function$;

CREATE OR REPLACE FUNCTION plants.day_energy_run(p_limit integer DEFAULT 300)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  t record; n int := 0; t0 timestamptz := clock_timestamp();
begin
  for t in
    select x.plant, x.day from plants.past_days() x where x.due
     order by x.day desc
     limit p_limit
  loop
    -- the plant's day-row lock: plants.now_save only tries it, so neither waits on the other in a cycle
    perform pg_advisory_xact_lock(hashtext('plants.day_energy'), hashtext(t.plant::text));
    insert into plants.day_energy select r.* from plants.day_figures(t.plant, t.day) r
    on conflict (plant_id, day) do update set
      pv = excluded.pv, load = excluded.load, imp = excluded.imp, exp = excluded.exp, chg = excluded.chg, dischg = excluded.dischg,
      pv_home = excluded.pv_home, pv_batt = excluded.pv_batt, pv_grid = excluded.pv_grid, batt_home = excluded.batt_home,
      batt_grid = excluded.batt_grid, grid_home = excluded.grid_home, grid_batt = excluded.grid_batt,
      measured = excluded.measured, independence = excluded.independence, final = excluded.final,
      src_synced = excluded.src_synced, src_refill = excluded.src_refill, has_batt = excluded.has_batt,
      has_grid = excluded.has_grid, built_at = excluded.built_at, sign_at = excluded.sign_at;
    n := n + 1;
    exit when clock_timestamp() - t0 > interval '40 seconds';
  end loop;
  return jsonb_build_object('days', n, 'ms', round(extract(epoch from clock_timestamp() - t0) * 1000));
end $function$;

CREATE OR REPLACE FUNCTION plants.slice_energy(p_plant bigint, p_lo bigint, p_cut bigint, OUT pv double precision, OUT load double precision, OUT imp double precision)
 RETURNS record
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  -- the minutes; a five-minute row that holds more of them takes the place of the minutes in its
  -- five. plpgsql: the plan is kept between calls (SOLAR-746)
  select coalesce(sum(z.pv), 0) / 60000, coalesce(sum(z.load), 0) / 60000, coalesce(sum(z.imp), 0) / 60000 into pv, load, imp
    from (select s.pv, s.load, s.imp from plants.minute_sums(p_plant, p_lo, p_cut + 1) s
          union all
          select coalesce(f.pv_w_avg * x.n, 0) - coalesce(s.pv, 0), coalesce(f.load_w_avg * x.n, 0) - coalesce(s.load, 0),
                 coalesce(f.grid_in_w_avg * x.n, 0) - coalesce(s.imp, 0)
            from public.agg_5m f
            cross join lateral (select f.n * least(1.0, (p_cut - p_cut % 60 - f.ts + 60) / 300.0)::double precision as n) x
            cross join lateral plants.minute_sums(p_plant, f.ts, least(f.ts + 300, p_cut + 1)) s
           where f.plant_id = p_plant and f.ts >= p_lo and f.ts <= p_cut and x.n > s.k) z;
end $function$;

CREATE OR REPLACE FUNCTION plants.trend_slices(p_plant bigint, p_at timestamp with time zone, p_tr jsonb, p_lo bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare tz text := plants.tz(p_plant);
begin
  -- D4: what each trend (p_tr: plants.now_base's) compares with on its matching day, up to as far into
  -- that day as p_at is into today (p_lo): {cut, mat: pv, load, imp}, or {none}. Every known inverter
  -- needs 90% of the minutes, its own plus the brand's refilled ones, from the minute rows or, where
  -- they are gone (kept 31 days), the five-minute rows (SOLAR-708); the finished days before it need
  -- figures too. No such day before (31 Oct has no 31 Sep): 'why' tells the card's (?) (SOLAR-713)
  return (
    select jsonb_object_agg(t.key, case
             when t.value->>'pa' is null then jsonb_build_object('none', true, 'why', 'no-day')
             when (t.value->>'ok')::boolean and (select coalesce(bool_and(c.n >= 0.9 * ((x.cut - x.lo) / 60 + 1)), false) from plants.slice_coverage(p_plant, x.lo, x.cut) c)
               then jsonb_build_object('cut', x.cut, 'mat', (select jsonb_build_array(e.pv, e.load, e.imp) from plants.slice_energy(p_plant, x.lo, x.cut) e))
             else jsonb_build_object('none', true) end)
      from jsonb_each(p_tr) t
      cross join lateral (select (t.value->>'pa')::date as pa) d
      cross join lateral (select y.lo, least(y.lo + extract(epoch from p_at)::bigint - p_lo, y.hi - 1) as cut   -- never past the matching day's end (a day 23 h long at a clock change)
                            from (select public.day_start_epoch_tz(d.pa, tz) as lo, public.day_start_epoch_tz(d.pa + 1, tz) as hi) y) x);
end $function$;

CREATE OR REPLACE FUNCTION plants.now_base(p_plant bigint, p_day date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
-- SOLAR-715: what a plant's figures need from the days before p_day, worked out once a day and
-- again when its rows change (v: plants.base_version). plants.now_figures adds today.
--   tot   week, month, year, lifetime: the 6 totals and 7 flows of the finished days. Each month
--         before this one counts its day rows when every day has figures, else the brand's month
--         row when there is one, else the day rows it has. This month counts its day rows.
--   mrow  this month's brand row when no day of this month before today has figures (a fresh
--         link): the month then shows the larger of it and today, as before
--   tr    each trend's finished days: this period's before today (cur), and the period before's
--         up to the matching day (prev, with ok: every one of them has figures)
--   days  the 29 days before p_day: date, 6 totals, 7 flows, measured
declare
  d date := p_day;
  w0 date := date_trunc('week', p_day)::date; m0 date := date_trunc('month', p_day)::date; y0 date := date_trunc('year', p_day)::date;
  mrow double precision[]; since date; tot jsonb; tr jsonb;
begin
  select array[pe.pv_kwh, coalesce(pe.load_kwh, 0), coalesce(pe.imp_kwh, 0), coalesce(pe.exp_kwh, 0),
               coalesce(pe.chg_kwh, 0), coalesce(pe.dischg_kwh, 0)] into mrow
    from public.plant_energy pe where pe.plant_id = p_plant and pe.bucket = 'month' and pe.period = m0 and pe.pv_kwh is not null
     and not exists (select 1 from plants.day_energy e where e.plant_id = p_plant and e.day >= m0 and e.day < d and e.pv is not null);

  -- one row for this week and one a month, their 13 figures in x; then each period's sum of them
  with spans as (
    select w0 as a, d as z, true as wk
    union all
    select m.a, least((m.a + interval '1 month')::date, d), false
      from (select m0 as a
            union select date_trunc('month', e.day)::date from plants.day_energy e where e.plant_id = p_plant and e.day < m0
            union select pe.period from public.plant_energy pe where pe.plant_id = p_plant and pe.bucket = 'month' and pe.period < m0 and pe.pv_kwh is not null) m),
  rows as materialized (
    select s.a, s.wk, case when pe.period is not null and f.n < s.z - s.a
                           then array[pe.pv_kwh, coalesce(pe.load_kwh, 0), coalesce(pe.imp_kwh, 0), coalesce(pe.exp_kwh, 0),
                                      coalesce(pe.chg_kwh, 0), coalesce(pe.dischg_kwh, 0), 0, 0, 0, 0, 0, 0, 0]
                           else array[f.pv, f.load, f.imp, f.exp, f.chg, f.dischg] || f.f end as x
      from spans s
      cross join lateral plants.period_figures(p_plant, s.a, s.z - 1) f
      left join public.plant_energy pe on pe.plant_id = p_plant and pe.bucket = 'month' and pe.period = s.a and pe.pv_kwh is not null
                                      and not s.wk and s.a < m0)
  select (select jsonb_object_agg(q.k, q.s) from (
            select p.k, (select jsonb_agg(u.v order by u.i) from (
                     select i, sum(r.x[i]) as v from rows r, generate_series(1, 13) i where r.wk = (p.k = 'week') and r.a >= p.a group by i) u) as s
              from (values ('week', w0), ('month', m0), ('year', y0), ('lifetime', '-infinity'::date)) p(k, a)) q),
         least((select min(r.a) from rows r where not r.wk and r.a < m0 and r.x[1] > 0),
               (select min(e.day) from plants.day_energy e where e.plant_id = p_plant and e.day >= m0 and e.day < d and e.pv > 0))
    into tot, since;

  -- D4's finished days: this period's before today, and the period before's up to the matching day
  -- (no such day before: 31 Oct has no 31 Sep)
  select jsonb_object_agg(t.k, case when t.pa is null then jsonb_build_object('pa', null)
           else jsonb_build_object('pa', t.pa, 'ok', p.n >= t.pa - t.ps,
                  'cur', jsonb_build_array(c.pv, c.load, c.imp), 'prev', jsonb_build_array(p.pv, p.load, p.imp)) end)
    into tr
    from (select x.k, x.cs, x.ps, case when x.k in ('today', 'week') or extract(day from x.back) = extract(day from d) then x.back end as pa
            from (values ('today', d, d - 1, d - 1), ('week', w0, w0 - 7, d - 7),
                         ('month', m0, (m0 - interval '1 month')::date, (d - interval '1 month')::date),
                         ('year', y0, (y0 - interval '1 year')::date, (d - interval '1 year')::date)) x(k, cs, ps, back)) t
    cross join lateral plants.period_figures(p_plant, t.cs, d - 1) c
    cross join lateral plants.period_figures(p_plant, t.ps, t.pa - 1) p;

  return jsonb_build_object('day', d, 'v', plants.base_version(p_plant), 'since', since, 'mrow', to_jsonb(mrow),
    'tot', tot,
    'tr', tr,
    'days', coalesce((select jsonb_agg(jsonb_build_array(e.day,
              round(e.pv::numeric, 4), round(e.load::numeric, 4), round(e.imp::numeric, 4), round(e.exp::numeric, 4),
              round(e.chg::numeric, 4), round(e.dischg::numeric, 4),
              round(e.pv_home::numeric, 4), round(e.pv_batt::numeric, 4), round(e.pv_grid::numeric, 4),
              round(e.batt_home::numeric, 4), round(e.batt_grid::numeric, 4), round(e.grid_home::numeric, 4),
              round(e.grid_batt::numeric, 4), e.measured::int) order by e.day)
                        from plants.day_energy e
                       where e.plant_id = p_plant and e.day between d - 29 and d - 1 and e.pv is not null), '[]'::jsonb));
end $function$;

CREATE OR REPLACE FUNCTION plants.now_figures(p_plant bigint, p_at timestamp with time zone, p_base jsonb, p_today jsonb, p_trends jsonb, p_raw double precision[], p_slices jsonb DEFAULT NULL::jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
-- SOLAR-715: every energy figure a plant shows, from one place. The finished days come from
-- plants.now_base (p_base, whose day is the answer's), today from plants.now_build's minute sums
-- (p_today: answer.today; p_raw: its pv, load, imp unrounded, for the trends, as the matching slice is).
-- Saved and independence: plants.day_ratios only, from the kWh as shown (SOLAR-729).
--   today, week, month, year, lifetime  pv, load, imp, exp, chg, dischg, flows, saved, independence
--   days    the last 30 days, today last: [date, 6 totals, 7 flows, measured]
--   trends  D4: so far this period against the same slice of the one before, up to the same plant
--           minute (p_trends: the ones worked out before, kept between 5-minute ticks; p_slices:
--           plants.trend_slices, when read already). kWh in place of % at 200% or more.
declare
  d date := p_base->>'day';
  rate double precision := (select c.tariff_import from public.plant_config c where c.plant_id = p_plant);
  b jsonb := p_base;
  t jsonb := p_today;
  td double precision[];
  x double precision[];
  k text; e jsonb; s jsonb; mat jsonb;
  r record;
  cur double precision[]; prv double precision[];
  trs jsonb := '{}'::jsonb;
  out jsonb;
begin
  if jsonb_typeof(t) = 'object' then
    td := array[(t->>'pv')::float8, (t->>'load')::float8, (t->>'imp')::float8, (t->>'exp')::float8,
                (t->>'chg')::float8, (t->>'dischg')::float8,
                (t->'flows'->>'pvHome')::float8, (t->'flows'->>'pvBatt')::float8, (t->'flows'->>'pvGrid')::float8,
                (t->'flows'->>'battHome')::float8, (t->'flows'->>'battGrid')::float8,
                (t->'flows'->>'gridHome')::float8, (t->'flows'->>'gridBatt')::float8];
  else
    t := null;
  end if;

  -- D4
  if p_trends is not null then
    trs := p_trends;
  else
    s := coalesce(p_slices, plants.trend_slices(p_plant, p_at, b->'tr', public.day_start_epoch_tz(d, plants.tz(p_plant))));
    foreach k in array array['today', 'week', 'month', 'year'] loop
      e := b->'tr'->k; mat := s->k->'mat';
      if s->k ? 'none' then trs := trs || jsonb_build_object(k, s->k); continue; end if;
      cur := array[(e->'cur'->>0)::float8 + coalesce(p_raw[1], td[1], 0), (e->'cur'->>1)::float8 + coalesce(p_raw[2], td[2], 0),
                   (e->'cur'->>2)::float8 + coalesce(p_raw[3], td[3], 0)];
      prv := array[(e->'prev'->>0)::float8 + (mat->>0)::float8, (e->'prev'->>1)::float8 + (mat->>1)::float8, (e->'prev'->>2)::float8 + (mat->>2)::float8];
      -- cut: where the matching slice ends (epoch s), for the card's (?): elapsed time from midnight,
      -- so at a clock change it is not the same clock time (SOLAR-713)
      trs := trs || jsonb_build_object(k, jsonb_build_object('cut', s->k->'cut') || plants.figure_trends(cur, prv, rate));
    end loop;
  end if;

  -- today as now_build has it; each period its finished days plus today. A month with no day rows
  -- yet (a fresh link) counts the larger of the brand's month row and today (mrow)
  out := jsonb_build_object('today', t, 'trends', trs, 'since', b->'since');
  foreach k in array array['week', 'month', 'year', 'lifetime'] loop
    x := array(select (b->'tot'->k->>(i - 1))::float8
                      + case when k <> 'week' and i <= 6 and b->'mrow' <> 'null'
                             then greatest((b->'mrow'->>(i - 1))::float8, coalesce(td[i], 0)) else coalesce(td[i], 0) end
                 from generate_series(1, 13) i);
    select * into r from plants.day_ratios(x[2], x[3], rate);
    out := out || jsonb_build_object(k, jsonb_build_object(
      'pv', round(x[1]::numeric, 4), 'load', round(x[2]::numeric, 4), 'imp', round(x[3]::numeric, 4),
      'exp', round(x[4]::numeric, 4), 'chg', round(x[5]::numeric, 4), 'dischg', round(x[6]::numeric, 4),
      'saved', round(r.saved::numeric, 4), 'independence', round(r.independence::numeric, 4),
      'flows', jsonb_build_object(
        'pvHome', round(x[7]::numeric, 4), 'pvBatt', round(x[8]::numeric, 4), 'pvGrid', round(x[9]::numeric, 4),
        'battHome', round(x[10]::numeric, 4), 'battGrid', round(x[11]::numeric, 4),
        'gridHome', round(x[12]::numeric, 4), 'gridBatt', round(x[13]::numeric, 4))));
  end loop;
  -- the 30 days' bars: the 29 before and today (0 before its first reading, as Power flow's Today)
  out := out || jsonb_build_object('days', (b->'days') || jsonb_build_array(
    jsonb_build_array(d) || coalesce((select jsonb_agg(round(coalesce(td[i], 0)::numeric, 4) order by i) from generate_series(1, 13) i), '[]'::jsonb)
    || jsonb_build_array((t is not null)::int)));
  return out;
end $function$;

CREATE OR REPLACE FUNCTION plants.now_build(p_plant bigint, p_old plants.now, p_at timestamp with time zone DEFAULT now(), p_full boolean DEFAULT false, p_trends boolean DEFAULT true, p_day date DEFAULT NULL::date, p_slices jsonb DEFAULT NULL::jsonb)
 RETURNS plants.now
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  o plants.now := p_old;
  n plants.now;
  c public.plant_config;
  tz text := plants.tz(p_plant);
  now_s bigint := extract(epoch from p_at)::bigint;
  d date := coalesce(p_day, (p_at at time zone tz)::date);   -- plants.now_save's; worked out for a build outside a save
  lo bigint := public.day_start_epoch_tz(d, tz);
  nxt bigint := public.day_start_epoch_tz(d + 1, tz);
  due bigint := nxt;
  last_ts bigint;
  inv record;
  invs jsonb := '{}'::jsonb;
  n_inv int := 0; n_late int := 0; n_off int := 0;
  st text; rh int; age bigint;
  status text; reason text; login text;
  words text[]; n_links int; all_gone boolean; last_try timestamptz;
  g_ts bigint; g_on boolean; g_now text; kind text; uses boolean; ask boolean := false; since bigint;
  batt jsonb; to_empty int; to_full int; fresh bigint;
  live jsonb; l_ts bigint; l_w double precision; l_soc double precision; l_sign int;
  g_lo bigint; g3_lo bigint; offs bigint[];
  t record; today jsonb; kept jsonb; cut bigint; newday boolean; again boolean;
  m record;
  fl double precision[];
  fetching boolean; gaps jsonb;
  -- the plant's own second of each 5 minutes for the trends and flows, so the plants' 5-minute
  -- work spreads over the 5 minutes (SOLAR-715)
  slot bigint := ((now_s - p_plant % 300) / 300) * 300 + p_plant % 300;
  tick boolean;
  fig jsonb;
  sgn text;
begin
  select * into c from public.plant_config x where x.plant_id = p_plant;
  -- the battery sign decision, read before the minutes: kept sums and flows of another decision
  -- (it may have turned the minutes round) are summed again (SOLAR-737)
  sgn := extract(epoch from c.batt_sign_updated_at)::text;
  n.plant := p_plant;
  n.built_at := p_at;
  select max(a.ts) into last_ts from public.agg_minute a where a.plant_id = p_plant;

  -- R1: each known inverter by its own uploads: when we first saw each new device time. One
  -- with no row in 2 days is a ghost (replaced, removed) and not listed (SOLAR-555).
  -- L1 (SOLAR-716): the live sample from the same newest rows: the inverters in the newest
  -- minute summed (one left out of it, SOLAR-296, adds nothing), each rounded first; one shared
  -- pack's charge from the first inverter by order (every one reads the same BMS), else the mean
  -- of the ones that read one. Carried rows count, as the poll keeps them (carry/skip).
  for inv in
    select y.*,
           sum(round(y.pv_w)) filter (where y.ts = y.top) over () as l_pv,
           sum(round(y.load_w)) filter (where y.ts = y.top) over () as l_load,
           sum(round(y.grid_w)) filter (where y.ts = y.top) over () as l_grid,
           sum(round(y.bw)) filter (where y.ts = y.top) over () as l_batt,
           -- the battery's direction from the watts as read, not rounded: no deadband
           sum(y.bw) filter (where y.ts = y.top) over () as l_braw,
           avg(y.soc) filter (where y.soc > 0 and y.ts = y.top) over () as l_avg,
           first_value(case when y.soc > 0 and y.ts = y.top then y.soc end)
             over (order by (y.soc > 0 and y.ts = y.top) desc nulls last, y.ord, y.sn
                   rows between unbounded preceding and unbounded following) as l_first
      from (select i.sn, x.dev, x.batt_w, x.ts, x.pv_w, x.load_w, x.grid_w, x.bw, x.soc, u.seen, u.k, u.first,
                   coalesce(mi.ord, 9999) as ord, max(x.ts) over () as top
              from plants.inverter_info i
              left join lateral (
                select case when r.device_time ~ '^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}$'
                            then extract(epoch from (r.device_time::timestamp at time zone tz))::bigint end as dev,
                       case when r.ts > now_s - 900 then r.batt_w end as batt_w, r.ts,
                       r.pv_w, r.load_w, r.grid_w, r.batt_w as bw, r.batt_soc as soc
                  from public.readings r
                 where r.sn = i.sn and r.plant_id = p_plant and r.ts > now_s - 2 * 86400 and r.ts <= now_s
                 order by r.ts desc limit 1) x on true
              left join plants.meta_info mi on mi.sn = i.sn
              cross join lateral (
                select max(q.f) as seen, min(q.f) as first, count(*) as k
                  from (select min(r.ts) as f from public.readings r
                         where r.sn = i.sn and r.plant_id = p_plant and r.ts > now_s - 1800 and r.ts <= now_s
                           and r.device_time is not null
                         group by r.device_time) q) u
             where i.plant_id = p_plant and x.ts is not null) y
     order by y.sn
  loop
    n_inv := n_inv + 1;
    if n_inv = 1 then
      live := jsonb_build_object('ts', inv.top, 'pv', inv.l_pv, 'load', inv.l_load, 'grid', inv.l_grid, 'batt', inv.l_batt,
        'battSign', sign(inv.l_braw),
        'soc', round(case when c.battery_banks = 'shared' then inv.l_first else inv.l_avg end));
    end if;
    -- the learned rhythm: about 60 s for a master, 300 s for a slave; 300 until learned
    rh := case when inv.k >= 2 then least(600, greatest(60, ((inv.seen - inv.first) / (inv.k - 1))::int)) else 300 end;
    -- one device time across the whole half hour: that upload is older than the window
    if inv.k = 1 and inv.first <= now_s - 1740 then inv.seen := null; end if;
    age := now_s - inv.seen;
    -- an upload already over 15 min old by its own clock when first seen is old news (R1)
    st := case when inv.seen is null or age > 900 or inv.seen - inv.dev > 900 then 'not_reporting'
               when age > 2 * rh then 'late' else 'on_time' end;
    if st = 'not_reporting' then n_off := n_off + 1; elsif st = 'late' then n_late := n_late + 1; end if;
    if st = 'on_time' then due := least(due, inv.seen + 2 * rh + 1);
    elsif st = 'late' then due := least(due, inv.seen + 901); end if;
    invs := invs || jsonb_build_object(inv.sn, jsonb_build_object('state', st, 'readAt', inv.dev, 'seenAt', inv.seen, 'rhythm', rh,
      -- B1 per inverter: the brand's sign, no threshold; none without a reading in 15 min
      'batt', case when inv.batt_w is null then 'unknown' when inv.batt_w > 0 then 'charging'
                   when inv.batt_w < 0 then 'discharging' else 'idle' end));
  end loop;

  -- R2
  n.first_read := coalesce(o.first_read, false) or plants.has_reading(p_plant, now_s);
  -- Paused: no paid (or free-week) place holds the plant; a refused login is a reason, not a pause
  if not exists (select 1 from billing.seats se
                   cross join lateral billing.accounts_live(array[se.account], p_at) al
                  where se.plant = p_plant and se.chosen_at <= p_at and (se.closed_at is null or se.closed_at > p_at)
                    and al.account = se.account and al.live and not al.must_choose) then status := 'paused';
  elsif not n.first_read then
    status := case when exists (select 1 from history.imports i where i.plant = p_plant and i.status = 'open')
                   then 'setting_up' else 'no_reading' end;
  elsif n_inv = 0 then status := case when last_ts > now_s - 900 then 'live' else 'offline' end;
  elsif n_off = n_inv then status := 'offline';
  elsif n_off + n_late > 0 then status := 'delayed';
  else status := 'live';
  end if;

  -- R3, R4: the logins that can read the plant, worded once
  -- only the links that still reach the plant: a removed route's login says nothing (R3)
  select array_agg(plants.login_word(l.id, p_at) order by l.id) filter (where lp.gone_at is null),
         count(*), coalesce(bool_and(lp.gone_at is not null), false),
         max(l.last_try_at) filter (where lp.gone_at is null)
    into words, n_links, all_gone, last_try
    from plants.login_plants lp join plants.logins l on l.id = lp.login
   where lp.plant = p_plant and l.status <> 'disabled';
  login := case when n_links = 0 or words is null then null
                when 'ok' = any (words) then 'ok'
                when 'reconnected' = any (words) then 'reconnected'
                when 'not_answering' = any (words) then 'not_answering'
                when 'couldnt_refresh' = any (words) then 'couldnt_refresh'
                else 'needs_reconnect' end;
  -- every login refused: said at once, while its last readings are still fresh or its history
  -- still loading, as nothing more will come (SOLAR-736)
  if status in ('delayed', 'offline', 'no_reading')
     or (status in ('live', 'setting_up') and login = 'needs_reconnect' and not all_gone) then
    reason := case
      when n_links = 0 or all_gone then 'plant_gone'
      when login = 'needs_reconnect' then 'login_refused'
      when login = 'reconnected' then 'reconnected'
      when login = 'not_answering' then 'brand_down'
      when login = 'couldnt_refresh' or last_try < p_at - interval '3 minutes' then 'our_side'
      else 'not_uploading' end;
    -- reasons turn on the logins' clocks: look again each minute
    due := least(due, now_s + 60);
  end if;

  -- G1, G3: one read of the grid minutes (SOLAR-716): the last 20 min, or back to the last
  -- build's newest minute when that is older (at most a day)
  g3_lo := greatest(coalesce(o.grid_seen_ts, now_s - 600), now_s - 86400) + 1;
  g_lo := least(now_s - 1200, g3_lo);
  with g as materialized (select * from private.grid_minutes(p_plant, g_lo, now_s + 60)),
  g3 as (select max(g.ts) filter (where g.present) as on_ts, max(g.ts) as last_ts,
                count(*) filter (where not g.present) as off_all
           from g where g.ts >= g3_lo)
  select g1.ts as g1_ts, g1.present as g1_on, g1.at as g1_at, g3.on_ts, g3.last_ts, g3.off_all,
         (select count(*) from g where g.ts > g3.on_ts and not g.present) as off_after,
         array(select g.ts from g where not g.present order by g.ts) as offs
    into m
    from g3 left join lateral (
      -- G1: the newest minute of the one grid rule whose evidence is under 10 min old
      select g.ts, g.present, g.at from g where g.ts >= now_s - 1200 and g.at >= now_s - 600
       order by g.ts desc limit 1) g1 on true;
  g_ts := m.g1_ts; g_on := m.g1_on; offs := m.offs;
  g_now := case when g_ts is null then 'unknown' when g_on then 'on' else 'off' end;
  if g_ts is not null then due := least(due, m.g1_at + 601); end if;

  -- G3: every known minute since the last build is counted once: On ends the Off run, Off adds to it
  n.grid_on_at := coalesce(o.grid_on_at,
    (select coalesce(max(g.ts), 0) from private.grid_minutes(p_plant, now_s - 2 * 86400, now_s) g where g.present));
  -- the first build counts the Off minutes since the last On of the 2 days before, and keeps a plant
  -- the old detection had as off-grid off-grid, so no plant reads as an outage after the release
  n.grid_off_n := coalesce(o.grid_off_n,
    greatest(case when c.features_source = 'detected' and c.has_grid = false then 1440 else 0 end,
             (select count(*) from private.grid_minutes(p_plant, n.grid_on_at + 1, now_s - 600) g where not g.present)));
  n.grid_seen_ts := coalesce(o.grid_seen_ts, now_s - 600);
  n.grid_on_from := o.grid_on_from;
  if m.last_ts is not null then
    if m.on_ts is not null then
      n.grid_off_n := m.off_after;
      n.grid_on_at := greatest(n.grid_on_at, m.on_ts);
    else
      n.grid_off_n := n.grid_off_n + m.off_all;
    end if;
    n.grid_seen_ts := m.last_ts;
  end if;
  -- the 7-day run: On now, with no gap of over 10 min in its On minutes
  if g_now = 'on' then
    n.grid_on_from := case when o.grid_on_from is null or coalesce(o.grid_on_at, 0) < g_ts - 600 - 60 then g_ts else o.grid_on_from end;
    n.grid_on_at := greatest(n.grid_on_at, g_ts);
    n.grid_off_n := 0;
  elsif g_now = 'off' then
    n.grid_on_from := null;
  end if;
  uses := case when c.features_source = 'user' then c.has_grid end;
  kind := case when g_now = 'on' then 'grid'
               when uses is false then 'off_grid'
               when uses is null and n.grid_off_n >= 1440 then 'off_grid'
               when g_now = 'off' then 'outage'
               else 'grid' end;
  -- the outage's start: the first Off minute after the last On (G2). From the read above when it
  -- reaches back to the last On; else the last build's, the last On unchanged, until the plant's
  -- 5-minute slot, which reads back (a late brand-history minute can move the start); else read back.
  if kind = 'outage' then
    if n.grid_on_at + 1 >= g_lo then
      since := (select min(x) from unnest(offs) x where x > n.grid_on_at);
    elsif not p_full and extract(epoch from o.built_at) >= slot and o.grid_on_at = n.grid_on_at
          and o.answer->'grid'->>'since' is not null then
      since := (o.answer->'grid'->>'since')::bigint;
    else
      since := (select min(g.ts) from private.grid_minutes(p_plant, n.grid_on_at + 1, now_s + 60) g where not g.present);
    end if;
  end if;
  ask := uses is false and g_now = 'on' and n.grid_on_from is not null and now_s - n.grid_on_from >= 7 * 86400
         and (c.grid_ask_at is null or c.grid_ask_at < to_timestamp(n.grid_on_from));

  -- B1, B2: the live sample's battery (L1), by the brand's sign (+ = charging), no threshold; none
  -- when the sample is over 15 min old
  if coalesce(c.has_battery, true) then
    if (live->>'ts')::bigint > now_s - 900 then
      l_ts := (live->>'ts')::bigint; l_w := (live->>'batt')::float8; l_soc := (live->>'soc')::float8;
      l_sign := (live->>'battSign')::int;
    end if;
    -- fresh: a reading read this time, not carried from an older upload, in the last 3 min
    select max(r.ts) into fresh from public.readings r
     where r.plant_id = p_plant and r.ts > now_s - 180 and r.ts <= now_s and not r.carried;
    if l_ts is not null and l_w is not null and fresh is not null
       and abs(l_w) >= 200 and c.battery_kwh > 0 and c.battery_reserve_pct is not null and l_soc is not null then
      if l_w < 0 then
        to_empty := round(greatest(l_soc - c.battery_reserve_pct, 0) / 100.0 * c.battery_kwh / (abs(l_w) / 1000.0) * 60);
      else
        to_full := round(greatest(100 - l_soc, 0) / 100.0 * c.battery_kwh / (l_w / 1000.0) * 60);
      end if;
    end if;
    batt := jsonb_build_object(
      'dir', case when l_sign is null then 'unknown' when l_sign > 0 then 'charging' when l_sign < 0 then 'discharging' else 'idle' end,
      'w', l_w, 'soc', l_soc, 'toEmpty', to_empty, 'toFull', to_full);
    if l_ts is not null then due := least(due, l_ts + 901); end if;
    if to_empty is not null or to_full is not null then due := least(due, fresh + 181); end if;
  end if;

  -- D1, D2, D3: today from the minute data, from minute 1; none before the day's first reading
  -- The sums up to 10 min ago are kept (n.sums) and grow by the minutes since; the last 10 min are
  -- summed each time, as a minute can still change there. What sums the whole day again: a new day
  -- (its first second: the plant's time zone changed too), another battery sign decision, or minutes that changed behind them (p_full: plants.now_banked,
  -- a refill's end).
  newday := (o.answer->>'dayStart')::bigint is distinct from lo;
  cut := greatest(lo, (now_s / 60) * 60 - 600);
  again := p_full or newday or o.sums->>'sign' is distinct from sgn or coalesce((o.sums->>'upto')::bigint > cut, true);
  kept := case when not again then o.sums end;
  select to_jsonb(s) || jsonb_build_object('day', d, 'upto', cut, 'sign', sgn) into n.sums
    from plants.minute_sums(p_plant, coalesce((kept->>'upto')::bigint, lo), cut, kept) s;
  select s.k, coalesce(s.pv, 0) / 60000 as pv, coalesce(s.load, 0) / 60000 as load, coalesce(s.imp, 0) / 60000 as imp,
         coalesce(s.exp, 0) / 60000 as exp, coalesce(s.chg, 0) / 60000 as chg, coalesce(s.dischg, 0) / 60000 as dischg
    into t from plants.minute_sums(p_plant, cut, nxt, n.sums) s;
  -- D4: every 5 min, and at once on a new day, whoever builds it, so no minute shows today's figures
  -- with yesterday's trends; a reader's save leaves the 5-minute ones to the job (p_trends)
  tick := newday or o.trends_at is null or (p_trends and extract(epoch from o.trends_at) < slot);
  -- SOLAR-715: today's flows from the day's 5-minute readings, with the trends and whenever the sums
  -- are made again, brought down to today's totals at each build as a past day's are (day_split)
  n.flows := case when again or tick then jsonb_build_object('f', coalesce(plants.day_flows_raw(p_plant, d), '{}')) else o.flows end;
  if t.k > 0 then
    fl := plants.day_split(array(select x::float8 from jsonb_array_elements_text(n.flows->'f') x),
                           array[round(t.pv::numeric, 2), round(t.load::numeric, 2), round(t.imp::numeric, 2),
                                 round(t.exp::numeric, 2), round(t.chg::numeric, 2), round(t.dischg::numeric, 2)]::float8[],
                           coalesce(c.has_battery, true), coalesce(kind, '') <> 'off_grid');
    -- from the kWh as sent below, so a figure printed from them agrees (SOLAR-729)
    select * into m from plants.day_ratios(round(t.load::numeric, 2)::float8, round(t.imp::numeric, 2)::float8, c.tariff_import);
    today := jsonb_build_object(
      'pv', round(coalesce(t.pv, 0)::numeric, 2), 'load', round(coalesce(t.load, 0)::numeric, 2),
      'imp', round(coalesce(t.imp, 0)::numeric, 2), 'exp', round(coalesce(t.exp, 0)::numeric, 2),
      'chg', round(coalesce(t.chg, 0)::numeric, 2), 'dischg', round(coalesce(t.dischg, 0)::numeric, 2),
      -- one formula (plants.day_ratios): what the house used that the grid did not supply, at the rate
      'saved', round(m.saved::numeric, 2),
      'independence', round(m.independence::numeric, 1),
      'flows', jsonb_build_object(
        'pvHome', round(fl[1]::numeric, 4), 'pvBatt', round(fl[2]::numeric, 4), 'pvGrid', round(fl[3]::numeric, 4),
        'battHome', round(fl[4]::numeric, 4), 'battGrid', round(fl[5]::numeric, 4),
        'gridHome', round(fl[6]::numeric, 4), 'gridBatt', round(fl[7]::numeric, 4)));
  end if;

  -- SOLAR-715: every figure from one place (plants.now_figures). The finished days' part (n.base)
  -- is worked out once a day, in the build that turns the day, and again when its rows change
  -- (plants.base_version: a day row built again by plants.day_energy_run after a refill, the
  -- brand's finished row or a battery or grid setting; a brand month row synced)
  n.base := case when not p_full and not newday and o.base->'v' = plants.base_version(p_plant)
                 then o.base else plants.now_base(p_plant, d) end;
  fig := plants.now_figures(p_plant, p_at, n.base, today, case when not tick then o.trends end,
                            case when t.k > 0 then array[t.pv, t.load, t.imp] end,
                            case when p_slices->'at' = to_jsonb(now_s) and p_slices->'tr' = n.base->'tr' then p_slices->'s' end);
  n.trends := fig->'trends';
  n.trends_at := case when tick then p_at else o.trends_at end;
  -- trends left to the job by a reader's save are due now, not at the next slot
  due := least(due, case when tick or extract(epoch from n.trends_at) >= slot then slot + 300 else now_s end);

  -- D5: a refill queued or running; today's gaps it is fetching, or that are lost for good
  fetching := exists (select 1 from history.days x where x.plant = p_plant and x.status = 'queued' and x.why = 'gap');
  select coalesce(jsonb_agg(jsonb_build_object('from', greatest(g.from_ts, lo), 'to', least(g.to_ts, nxt), 'state', s.state)
                            order by g.from_ts), '[]'::jsonb)
    into gaps
    from private.gaps g
    cross join lateral (
      -- lost: the day's refill is over and the hole is still empty, so the brand had nothing for it
      select case when exists (select 1 from history.days x where x.plant = p_plant and x.day = d and x.kind = 'minutes' and x.status = 'queued') then 'fetching'
                  when exists (select 1 from history.days x where x.plant = p_plant and x.day = d and x.kind = 'minutes' and x.why = 'gap'
                                  and x.status in ('done', 'given_up'))
                   and not exists (select 1 from public.agg_minute a where a.plant_id = p_plant and a.ts > g.from_ts and a.ts < g.to_ts)
                  then 'lost' end as state) s
   where g.plant_id = p_plant and g.to_ts > lo and g.from_ts < nxt and s.state is not null;
  if fetching then due := least(due, now_s + 60); end if;

  n.due_at := to_timestamp(greatest(due, now_s + 1));
  n.answer := jsonb_build_object(
    'at', now_s, 'day', d, 'dayStart', lo, 'nextMidnight', nxt, 'tz', tz,
    'status', status, 'reason', reason, 'login', login,
    'brand', (select b2.display_name from plants.brands b2 where b2.code = plants.brand_of(p_plant)),
    'lastTs', last_ts,
    -- L1: live watts and charge; nothing read in 2 days keeps the last sample
    'live', coalesce(live, o.answer->'live'),
    'inverters', invs, 'late', n_late, 'notReporting', n_off, 'total', n_inv,
    'grid', jsonb_build_object('now', g_now, 'at', g_ts, 'kind', kind, 'uses', uses, 'since', since, 'askBack', ask),
    'battery', batt,
    'today', today,
    'trends', n.trends,
    'figures', fig - 'trends',
    -- the past days' stamp: it changes when a day row is built again (a refill, a rebuild) or the
    -- battery's sign is turned on the stored minutes, so a day graph kept in the browser is asked
    -- for again (SOLAR-717)
    'dayRev', left(md5((n.base->'v')::text || coalesce(c.batt_sign_updated_at::text, '')), 8),
    'fetching', fetching, 'gaps', gaps);
  return n;
end $function$;

CREATE OR REPLACE FUNCTION plants.now_save(p_plant bigint, p_at timestamp with time zone DEFAULT now(), p_full boolean DEFAULT false, p_trends boolean DEFAULT true)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare o plants.now; n plants.now; d date; s jsonb;
begin
  -- the trends' past days, the long part of the job's 5-minute work, are read before the lock, so a
  -- poll's save of the plant waits for the short part only; now_build reads them again unless the
  -- moment and the finished days are still these (SOLAR-746)
  if p_trends then
    s := (select jsonb_build_object('at', x.at, 'tr', x.tr, 's', plants.trend_slices(p_plant, p_at, x.tr, x.lo))
            from (select extract(epoch from p_at)::bigint as at, n2.base->'tr' as tr, (n2.answer->>'dayStart')::bigint as lo
                    from plants.now n2 where n2.plant = p_plant and n2.trends_at < p_at - interval '290 seconds'
                                         and (n2.answer->>'nextMidnight')::bigint > extract(epoch from p_at)) x);
  end if;
  -- one build at a time per plant: the G3 counters count each minute once
  perform pg_advisory_xact_lock(hashtext('plants.now'), hashtext(p_plant::text));
  select * into o from plants.now where plant = p_plant;
  -- a build stamped later is already saved (a job that took the lock first, though this save
  -- began before it): build again at that moment, never back in time. The lock orders the builds,
  -- and each reads what was saved before it took the lock, so this one sees all that one saw and
  -- this save's own readings too; skipping lost them until the next build (SOLAR-716)
  p_at := greatest(p_at, o.built_at);
  -- the plant's day, worked out here and nowhere else in a build: after the lock and the line above,
  -- as a save begun before midnight may be built after it (SOLAR-753)
  d := (p_at at time zone plants.tz(p_plant))::date;
  -- SOLAR-715: the build that turns the day has yesterday's row to count, before the day job
  -- comes round (plants.day_energy_run builds it again as its last minutes land). Never waits on
  -- the day job: the plant's day-row lock, tried (the job takes it before it writes a row). The
  -- job runs at 2-27/5 and 32-57/5 past the hour for at most 40 s, so it never holds it at a
  -- plant's midnight in a zone on the hour or half hour
  if not exists (select 1 from plants.day_energy e where e.plant_id = p_plant and e.day = d - 1)
     and (select x.due and x.minutes from plants.past_days(p_plant, d - 1, p_at) x)
     and pg_try_advisory_xact_lock(hashtext('plants.day_energy'), hashtext(p_plant::text)) then
    insert into plants.day_energy select r.* from plants.day_figures(p_plant, d - 1) r on conflict (plant_id, day) do nothing;
  end if;
  n := plants.now_build(p_plant, o, p_at, p_full, p_trends, d, s);
  insert into plants.now values (n.*)
  on conflict (plant) do update set
    answer = excluded.answer, due_at = excluded.due_at, built_at = excluded.built_at, first_read = excluded.first_read,
    grid_on_at = excluded.grid_on_at, grid_on_from = excluded.grid_on_from, grid_off_n = excluded.grid_off_n,
    grid_seen_ts = excluded.grid_seen_ts, trends = excluded.trends, trends_at = excluded.trends_at, sums = excluded.sums,
    flows = excluded.flows, base = excluded.base;
  return n.answer;
end $function$;

CREATE OR REPLACE FUNCTION plants.now_banked(p_plant bigint, p_rows jsonb, p_at timestamp with time zone)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  -- SOLAR-735: today's kept sums only grow forward. Minutes banked behind them (p_rows), whatever
  -- queued the refill and however its step ends, sum today again at once. The build's lock first, so
  -- no build moves the kept sums past these minutes between this look and the commit
  perform pg_advisory_xact_lock(hashtext('plants.now'), hashtext(p_plant::text));
  if exists (select 1 from plants.now o, jsonb_array_elements(p_rows) r
              where o.plant = p_plant and (r->>'ts')::bigint < (o.sums->>'upto')::bigint
                and (r->>'ts')::bigint >= public.day_start_epoch_tz((o.sums->>'day')::date, plants.tz(p_plant))) then
    perform plants.now_save(p_plant, greatest(p_at, clock_timestamp()), true);
  end if;
end $function$;

CREATE OR REPLACE FUNCTION history.bank_minutes(p_id bigint, p_claim uuid, p_rows jsonb, p_source text, p_at timestamp with time zone DEFAULT now())
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
 SET lock_timeout TO '1s'
 SET statement_timeout TO '10s'
AS $function$
declare pl bigint := history.held('day', p_id, p_claim, p_at); n int;
begin
  perform set_config('billing.guarded', 'on', true);
  n := public.q_insert_recovered(pl, p_rows, p_source);
  perform set_config('billing.guarded', 'off', true);
  -- a build holds the plant's lock for well under a second; the 5 s only spares a slow one a refill's retry
  if n > 0 then
    perform set_config('lock_timeout', '5s', true);
    perform plants.now_banked(pl, p_rows, p_at);
  end if;
  return n;
end $function$;

CREATE OR REPLACE FUNCTION public.day_rows_ready(p_plant bigint, p_day date)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- a report waits until the day rows it sums hold p_day's last uploads (SOLAR-715)
  select coalesce((select x.ready from plants.past_days(p_plant, p_day) x), true)
$function$;

revoke all on function plants.minute_sums(bigint, bigint, bigint, jsonb), plants.day_final(timestamptz, timestamptz),
  plants.past_days(bigint, date, timestamptz), plants.period_figures(bigint, date, date),
  plants.now_figures(bigint, timestamptz, jsonb, jsonb, jsonb, double precision[], jsonb),
  plants.now_build(bigint, plants.now, timestamptz, boolean, boolean, date, jsonb),
  plants.trend_slices(bigint, timestamptz, jsonb, bigint),
  plants.now_banked(bigint, jsonb, timestamptz) from public, anon, authenticated;
