-- SOLAR-790 step 2a: the history day step feeds the blocks.
--
-- * The day step banks each inverter's own samples (power in the brand's sign, SOC, and what the
--   same web call gives: temperatures, volts, Hz, relay, import/export) into public.inverter_history,
--   then rebuilds that plant-day's blocks (history.build_day -> plants.blocks_build). The summed
--   minutes still go to agg_minute until the readers move to the blocks (step 3); the import holds
--   each inverter's samples by its stored hold (history_jobs 'holds', private.hold_s).
-- * No separate temperature ("extras") step: the day step's one call per inverter brings them.
--   Queued extras steps are dropped; yesterday's check queues a day step instead. A day's
--   temperatures count as held on the AC side alone (the web call has no DC TEMP).
-- * Holes are found in the blocks as well as in the minutes (history.block_gap).
-- * Totals: a plant gets a full step while a finished month lacks day rows (history.months_missing),
--   not every Sunday.
-- * Totals queued once per local day at the first hourly run after 00:10 (history.totals_days), not in
--   hour 0 only (a clock change or a missed run skipped a day). Jobs (SOLAR-794 items 16, 13): history-totals
--   hourly at :11; grid-off unscheduled (its tables kept); retention-trim daily 04:53.

begin;

-- a lock this needs that a running step holds: wait 5 s, then fail whole (nothing applied) and run
-- again, rather than queue the reader's writes behind it; a deadlock fails it whole the same way
set local lock_timeout = '5s';

-- SOLAR-790 (d): a step reserves the most it can spend; the minute it was taken in, so what it did
-- not spend goes back to that minute (history.spent). First: these take the tables whole, so no
-- worker that already holds a day can be waiting on an import this migration locked below
alter table history.days add column if not exists taken_at timestamptz;
alter table history.totals add column if not exists taken_at timestamptz;

-- SOLAR-790 (a): each month whose day rows a totals step asked, with the days that came back and the
-- fetches so far; a finished month is held once every day has a row or after 3 fetches (history.month_held)
create table if not exists history.month_fetches (
  plant_id   bigint not null references plants.plants (id) on delete cascade,
  month      date not null,
  days       smallint not null default 0,
  tries      smallint not null default 0,
  fetched_at timestamptz not null default now(),
  primary key (plant_id, month)
);
alter table history.month_fetches enable row level security;
revoke all on history.month_fetches from public, anon, authenticated;

-- each plant's last local day queued for its totals (history.totals_queue)
create table if not exists history.totals_days (
  plant_id bigint primary key references plants.plants (id) on delete cascade,
  day   date not null
);
alter table history.totals_days enable row level security;
revoke all on history.totals_days from public, anon, authenticated;

-- the temperature step is now the day step's; an import left with nothing queued is done (only
-- step_done closes one, and no step of it will run again). Imports locked first, as take and
-- step_done do (import, then day)
select count(*) from (select 1 from history.imports i
                       where i.status = 'open'
                         and exists (select 1 from history.days d where d.import = i.id and d.kind = 'extras' and d.status = 'queued')
                       order by i.id for update) locked;
with dropped as (
  update history.days set status = 'dropped', note = 'temperatures come with the day step (SOLAR-790)', closed_at = now(),
                          claim = null, claimed_until = null
   where kind = 'extras' and status = 'queued' and (claimed_until is null or claimed_until <= now())
  returning id, import)
update history.imports i set status = 'done', finished_at = now(), next_at = null
 where i.status = 'open' and i.id in (select d.import from dropped d where d.import is not null)
   -- one statement sees the days as they were: the ones just dropped still read queued
   and not exists (select 1 from history.days x where x.import = i.id and x.status = 'queued'
                    and x.id not in (select d.id from dropped d));

CREATE OR REPLACE FUNCTION public.q_insert_inverter_history(p_plant bigint, p_sn text, p_rows jsonb)
 RETURNS integer
 LANGUAGE plpgsql
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare n integer;
begin
  with src as (
    -- one row per ts (ON CONFLICT cannot touch a row twice); duplicates merge per field
    select (r->>'ts')::bigint                  as ts,
           max(nullif(r->>'ac', '')::real)    as ac_c,
           max(nullif(r->>'dc', '')::real)    as dc_c,
           max(nullif(r->>'vac', '')::real)   as vac_v,
           max(nullif(r->>'fac', '')::real)   as fac_hz,
           max(nullif(r->>'gfac', '')::real)  as grid_fac_hz,
           -- the web host's day call only (SOLAR-787)
           max(nullif(r->>'bt', '')::real)    as batt_c,
           max(nullif(r->>'bv', '')::real)    as batt_v,
           max(nullif(r->>'gv', '')::real)    as grid_v,
           max(nullif(r->>'relay', '')::real)::smallint as relay,
           max(nullif(r->>'imp', '')::real)   as import_kwh,
           max(nullif(r->>'exp', '')::real)   as export_kwh,
           -- the day step's power samples, in the brand's own sign (SOLAR-790): the blocks are built from them
           max(nullif(r->>'pv', '')::real)    as pv_w,
           max(nullif(r->>'load', '')::real)  as load_w,
           max(nullif(r->>'grid', '')::real)  as grid_w,
           max(nullif(r->>'batt', '')::real)  as batt_w,
           max(nullif(r->>'soc', '')::real)   as soc
      from jsonb_array_elements(p_rows) r
     where (r->>'ts') ~ '^\d+$'
     group by 1
  ),
  ins as (
    insert into public.inverter_history as h (plant_id, sn, ts, ac_c, dc_c, vac_v, fac_hz, grid_fac_hz,
                                              batt_c, batt_v, grid_v, relay, import_kwh, export_kwh,
                                              pv_w, load_w, grid_w, batt_w, soc)
    select p_plant, p_sn, ts, ac_c, dc_c, vac_v, fac_hz, grid_fac_hz, batt_c, batt_v, grid_v, relay, import_kwh, export_kwh,
           pv_w, load_w, grid_w, batt_w, soc from src
    on conflict (sn, ts) do update
      set ac_c        = coalesce(excluded.ac_c,        h.ac_c),
          dc_c        = coalesce(excluded.dc_c,        h.dc_c),
          vac_v       = coalesce(excluded.vac_v,       h.vac_v),
          fac_hz      = coalesce(excluded.fac_hz,      h.fac_hz),
          grid_fac_hz = coalesce(excluded.grid_fac_hz, h.grid_fac_hz),
          batt_c      = coalesce(excluded.batt_c,      h.batt_c),
          batt_v      = coalesce(excluded.batt_v,      h.batt_v),
          grid_v      = coalesce(excluded.grid_v,      h.grid_v),
          relay       = coalesce(excluded.relay,       h.relay),
          import_kwh  = coalesce(excluded.import_kwh,  h.import_kwh),
          export_kwh  = coalesce(excluded.export_kwh,  h.export_kwh),
          pv_w        = coalesce(excluded.pv_w,        h.pv_w),
          load_w      = coalesce(excluded.load_w,      h.load_w),
          grid_w      = coalesce(excluded.grid_w,      h.grid_w),
          batt_w      = coalesce(excluded.batt_w,      h.batt_w),
          soc         = coalesce(excluded.soc,         h.soc),
          plant_id    = excluded.plant_id
      where (h.plant_id, h.ac_c, h.dc_c, h.vac_v, h.fac_hz, h.grid_fac_hz, h.batt_c, h.batt_v, h.grid_v, h.relay, h.import_kwh, h.export_kwh,
             h.pv_w, h.load_w, h.grid_w, h.batt_w, h.soc)
            is distinct from
            (excluded.plant_id,
             coalesce(excluded.ac_c,        h.ac_c),
             coalesce(excluded.dc_c,        h.dc_c),
             coalesce(excluded.vac_v,       h.vac_v),
             coalesce(excluded.fac_hz,      h.fac_hz),
             coalesce(excluded.grid_fac_hz, h.grid_fac_hz),
             coalesce(excluded.batt_c,      h.batt_c),
             coalesce(excluded.batt_v,      h.batt_v),
             coalesce(excluded.grid_v,      h.grid_v),
             coalesce(excluded.relay,       h.relay),
             coalesce(excluded.import_kwh,  h.import_kwh),
             coalesce(excluded.export_kwh,  h.export_kwh),
             coalesce(excluded.pv_w,        h.pv_w),
             coalesce(excluded.load_w,      h.load_w),
             coalesce(excluded.grid_w,      h.grid_w),
             coalesce(excluded.batt_w,      h.batt_w),
             coalesce(excluded.soc,         h.soc))
    returning 1)
  select count(*) into n from ins;
  return n;
end $function$;

CREATE OR REPLACE FUNCTION history.build_day(p_id bigint, p_claim uuid, p_at timestamp with time zone DEFAULT now())
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
 SET lock_timeout TO '5s'
 SET statement_timeout TO '30s'
AS $function$
-- SOLAR-790: a day step's blocks, once its inverters' samples are banked (history.bank_extras): the
-- plant's whole day rebuilt from the raw readings and samples, by the one builder. Returns the
-- inverter blocks written.
declare
  pl bigint := history.held('day', p_id, p_claim, p_at);
  d date := (select x.day from history.days x where x.id = p_id);
  tz text := plants.tz(pl);
begin
  return plants.blocks_build(pl, public.day_start_epoch_tz(d, tz), public.day_start_epoch_tz(d + 1, tz));
end $function$;

CREATE OR REPLACE FUNCTION history.block_gap(p_plant bigint, p_day date, p_at timestamp with time zone DEFAULT now())
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- SOLAR-790: a day whose blocks miss over 5% of its time on any of the plant's inverters (the
  -- daily self-check's bar), up to 10 minutes ago. Time before the plant's first block is not
  -- judged (none yet: nothing is; converted plant-level blocks, sn = '', don't count): its history is
  -- converted from the old tables, not fetched again.
  -- Only inverters with a block within 2 days either side of the day: a replaced one is no hole; one
  -- back the morning after a dead day is.
  with b as (select greatest(public.day_start_epoch_tz(p_day, plants.tz(p_plant)),
                             least(coalesce((select min(k.ts) from plants.inverter_5m k where k.plant_id = p_plant and k.sn <> '' and k.covered_s > 0), 9e18::bigint),
                                   -- a day step's samples with no blocks yet (its rebuild failed) are judged too
                                   coalesce((select min(h.ts) from public.inverter_history h
                                              where h.plant_id = p_plant and h.pv_w is not null
                                                and h.ts >= public.day_start_epoch_tz(p_day, plants.tz(p_plant))
                                                and h.ts < public.day_start_epoch_tz(p_day + 1, plants.tz(p_plant))), 9e18::bigint))) as lo,
                    least(public.day_start_epoch_tz(p_day + 1, plants.tz(p_plant)), extract(epoch from p_at)::bigint - 600) as hi)
  select exists (
    select 1 from b, plants.inverter_info i
     where i.plant_id = p_plant and b.hi - b.lo >= 1800
       and (exists (select 1 from plants.inverter_5m k where k.plant_id = p_plant and k.sn = i.sn
                      and k.ts >= b.lo - 2 * 86400 and k.ts < b.hi + 2 * 86400 and k.covered_s > 0)
            or exists (select 1 from public.inverter_history h where h.plant_id = p_plant and h.sn = i.sn
                        and h.ts >= b.lo and h.ts < b.hi and h.pv_w is not null))
       and coalesce((select sum(k.covered_s) from plants.inverter_5m k
                      where k.plant_id = p_plant and k.sn = i.sn and k.ts >= b.lo and k.ts < b.hi), 0) < 0.95 * (b.hi - b.lo))
$function$;


CREATE OR REPLACE FUNCTION history.check_queue(p_at timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  p bigint; tz text; today date; fl bigint; d date; lo bigint; hi bigint; have bigint;
  now_ts bigint := extract(epoch from p_at)::bigint;
  queued int := 0; given_up int;
begin
  update history.days x set status = 'given_up', note = 'left the 14-day window', closed_at = p_at,
                            claim = null, claimed_until = null
   where x.status = 'queued' and x.why in ('gap', 'check')
     and x.day < (p_at at time zone plants.tz(x.plant))::date - 13
     and (x.claimed_until is null or x.claimed_until <= p_at);
  get diagnostics given_up = row_count;
  for p in select distinct r.plant from billing.reading_routes(p_at) r order by 1 loop
    tz := plants.tz(p);
    today := (p_at at time zone tz)::date;
    fl := history.floor_ts(p);
    continue when fl is null;
    for d in select today - g from generate_series(0, 13) g loop
      lo := greatest(public.day_start_epoch_tz(d, tz), (ceil(fl / 60.0) * 60)::bigint);
      hi := least(public.day_start_epoch_tz(d + 1, tz), ((now_ts - 600) / 60) * 60);
      continue when hi <= lo;
      select count(*) into have from public.agg_minute a
       where a.plant_id = p and a.ts >= lo and a.ts < hi and a.source <> 'poller_partial' and a.ts % 60 = 0;
      -- a hole in the minutes or in the blocks (SOLAR-790): the day step fills both
      if have < (hi - lo) / 60 or history.block_gap(p, d, p_at) then
        insert into history.days (plant, day, kind, why, due_at) values (p, d, 'minutes', 'check', p_at)
        on conflict (plant, day, kind) where status = 'queued' do nothing;
        queued := queued + 1;
      end if;
    end loop;
    -- yesterday's temperatures: the same day step brings them (one call per inverter, SOLAR-790)
    if not history.has_extras(p, today - 1) then
      insert into history.days (plant, day, kind, why, due_at) values (p, today - 1, 'minutes', 'check', p_at)
      on conflict (plant, day, kind) where status = 'queued' do nothing;
      queued := queued + 1;
    end if;
  end loop;
  perform history.clean(p_at);
  return jsonb_build_object('minute_days', queued, 'given_up', given_up);
end $function$;

CREATE OR REPLACE FUNCTION history.has_extras(p_plant bigint, p_day date)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- a day's temperatures held: the AC side (the web host's day call has no DC TEMP, SOLAR-790)
  with b as (select public.day_start_epoch_tz(p_day, plants.tz(p_plant)) lo,
                    public.day_start_epoch_tz(p_day + 1, plants.tz(p_plant)) hi),
  inv as (select i.sn from plants.inverter_info i where i.plant_id = p_plant)
  select exists (select 1 from inv)
     and not exists (
       select 1 from inv, b
        where (select count(*) from public.inverter_history h
                where h.plant_id = p_plant and h.sn = inv.sn and h.ts >= b.lo and h.ts < b.hi
                  and h.ac_c is not null) < 100
          and (select count(*) from public.inverter_history_5m h
                where h.plant_id = p_plant and h.sn = inv.sn and h.ts >= b.lo and h.ts < b.hi
                  and h.ac_max is not null) < 100)
$function$;

CREATE OR REPLACE FUNCTION history.start(p_plant bigint, p_account uuid, p_reason text, p_pace_s integer DEFAULT 0, p_fetch_no integer DEFAULT 0, p_at timestamp with time zone DEFAULT now())
 RETURNS bigint
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  accs uuid[];
  imp bigint;
  tz text := plants.tz(p_plant);
  top date;
  n int := history.days_back();
  gone timestamptz;
  want text[];
begin
  if p_reason not in ('link', 'restart', 'switch') then
    raise exception 'history.start: unknown reason %', p_reason;
  end if;
  if private.history_deleting(p_plant) then return null; end if;
  if p_account is null then
    accs := array(select distinct r.account from billing.reading_routes(p_at) r where r.plant = p_plant order by 1);
  elsif billing.holds_plant(p_account, p_plant, p_at) then
    accs := array[p_account];
  end if;
  if coalesce(cardinality(accs), 0) = 0 then return null; end if;
  top := (p_at at time zone tz)::date - 1;

  select i.id into imp from history.imports i where i.plant = p_plant and i.status = 'open' for update;
  if imp is null then
    -- the kWh totals back to the first year (H2), queued whether or not a day is left below
    insert into history.totals as t (plant, full_sweep, due_at) values (p_plant, true, p_at)
    on conflict (plant) do update set full_sweep = true, due_at = least(t.due_at, excluded.due_at);
    -- a day already fetched in full is not asked for again (SOLAR-780): a second account turning
    -- the plant on found every day there and fetched all 60 anew. Only an import's done row
    -- counts: it asked for the whole day (history.missing); a gap or check row may have asked for
    -- part of it. Done rows live 7 days (history.clean); one closed before the plant's history
    -- was last deleted does not count, nor a day that holds no reading (the cloud may have had
    -- none then and send it later). Nothing left to fetch: no import, so no "Loading history".
    gone := (select max(l.at) from private.history_delete_log l where l.plant_id = p_plant);
    want := array(select (top - g)::text || ':' || x.k
                    from generate_series(0, n - 1) g cross join (values ('minutes')) x(k)
                   where not exists (select 1 from history.days d
                                      where d.plant = p_plant and d.day = top - g and d.kind = x.k
                                        and d.status = 'done' and not d.grid_only and d.import is not null
                                        and d.closed_at > coalesce(gone, '-infinity'))
                     or not exists (select 1 from public.agg_minute a
                                     where a.plant_id = p_plant
                                       and a.ts >= public.day_start_epoch_tz(top - g, tz)
                                       and a.ts <  public.day_start_epoch_tz(top - g + 1, tz))
                        and not exists (select 1 from public.agg_5m f
                                         where f.plant_id = p_plant
                                           and f.ts >= public.day_start_epoch_tz(top - g, tz)
                                           and f.ts <  public.day_start_epoch_tz(top - g + 1, tz)));
    if cardinality(want) = 0 then return null; end if;
    insert into history.imports (plant, reason, requested_at, floor_day, top_day)
    values (p_plant, p_reason, p_at, top - (n - 1), top) returning id into imp;
    -- newest first (H5): the walk orders by day; a gap or check row already open joins the import
    insert into history.days as d (plant, import, day, kind, why, due_at)
    select p_plant, imp, split_part(w, ':', 1)::date, split_part(w, ':', 2), 'import', p_at
      from unnest(want) w
    on conflict (plant, day, kind) where status = 'queued'
    do update set import = excluded.import, why = 'import', grid_only = false;
  end if;
  insert into history.import_accounts as a (import, account, reason, pace_s, fetch_no, requested_at)
  select imp, x, p_reason, greatest(coalesce(p_pace_s, 0), 0), coalesce(p_fetch_no, 0), p_at from unnest(accs) x
  on conflict (import, account) do update
     set reason = excluded.reason, pace_s = excluded.pace_s, fetch_no = excluded.fetch_no,
         requested_at = excluded.requested_at, left_at = null;
  -- the fastest account on it sets the pace (H3): one at full speed brings the next step in now
  if coalesce(p_pace_s, 0) = 0 then
    update history.imports set next_at = least(next_at, p_at) where id = imp and started_at is not null;
  end if;
  return imp;
end $function$;

CREATE OR REPLACE FUNCTION history.progress(p_plant bigint)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  with i as (select x.* from history.imports x where x.plant = p_plant and x.status = 'open'),
  q as (select d.kind, count(*) as total, count(*) filter (where d.status = 'queued') as todo,
               max(d.day) filter (where d.status = 'queued') as top
          from history.days d join i on d.import = i.id group by d.kind),
  s as (select public.today_tz(plants.tz(p_plant)) as today, plants.tz(p_plant) as tz)
  select jsonb_build_object(
    'fetching', exists (select 1 from i),
    'percent', case when exists (select 1 from i)
                    then floor(100.0 * coalesce(sum(q.total - q.todo), 0) / greatest(coalesce(sum(q.total), 0), 1))::int end,
    'floor', (select i.floor_day from i),
    'minutesTo', (select q.top from q where q.kind = 'minutes'),
    -- the day step brings a day's temperatures with its minutes (SOLAR-790)
    'extrasTo', (select q.top from q where q.kind = 'minutes'),
    'days', case when exists (select 1 from i) then
              (select count(*) from s, generate_series(0, history.days_back() - 1) g(n)
                where exists (select 1 from public.agg_minute a
                               where a.plant_id = p_plant
                                 and a.ts >= public.day_start_epoch_tz(s.today - g.n, s.tz)
                                 and a.ts <  public.day_start_epoch_tz(s.today - g.n + 1, s.tz))
                   or exists (select 1 from public.agg_5m f
                               where f.plant_id = p_plant
                                 and f.ts >= public.day_start_epoch_tz(s.today - g.n, s.tz)
                                 and f.ts <  public.day_start_epoch_tz(s.today - g.n + 1, s.tz)))
            else history.days_back() end,
    'window', history.days_back())
  from q
$function$;



drop function if exists history.spent(integer, integer, integer, timestamp with time zone);
drop function if exists history.bank_totals(bigint, uuid, jsonb, timestamp with time zone);

CREATE OR REPLACE FUNCTION history.month_held(p_plant bigint, p_month date)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- a finished month's day rows are held when every day of it has one, or after 3 fetches (days
  -- the brand never had, before commissioning or a dead logger, don't come on a 4th try)
  -- (SOLAR-790 (a): a month with only some days fetched no longer counts as held)
  select (select count(*) from public.plant_energy e
           where e.plant_id = p_plant and e.bucket = 'day'
             and e.period >= p_month and e.period < (p_month + interval '1 month')::date)
         >= extract(day from (p_month + interval '1 month' - interval '1 day'))
      or coalesce((select f.tries >= 3 from history.month_fetches f where f.plant_id = p_plant and f.month = p_month), false)
$function$;

CREATE OR REPLACE FUNCTION history.months_missing(p_plant bigint, p_at timestamp with time zone DEFAULT now())
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- a finished month the brand's month rows say made solar, whose day rows are not held yet: the
  -- plant still needs a full totals step (SOLAR-790; it replaced the weekly sweep)
  select exists (
    select 1 from public.plant_energy e
     where e.plant_id = p_plant and e.bucket = 'month' and e.pv_kwh > 0
       and e.period < date_trunc('month', p_at at time zone plants.tz(p_plant))::date
       and not history.month_held(p_plant, e.period))
$function$;


CREATE OR REPLACE FUNCTION history.totals_queue(p_at timestamp with time zone DEFAULT now())
 RETURNS integer
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- run hourly; each plant once per local day, at the first run after 00:10 there (by date, not by
  -- hour: a day with a clock change or a missed run still gets its fetch)
  with due as (
    select r.plant, (p_at at time zone plants.tz(r.plant))::date as day
      from (select distinct plant from billing.reading_routes(p_at)) r
     where (p_at at time zone plants.tz(r.plant))::time >= time '00:10'
  ),
  mark as (
    insert into history.totals_days as d (plant_id, day)
    select plant, day from due
    on conflict (plant_id) do update set day = excluded.day where d.day < excluded.day
    returning d.plant_id as plant
  ),
  ins as (
    insert into history.totals as t (plant, full_sweep, due_at)
    -- this year and the last 2 months; in full while a finished month lacks its day rows
    -- (SOLAR-790: finished months are not fetched again, so no weekly sweep)
    select m.plant, history.months_missing(m.plant, p_at), p_at
      from mark m
    on conflict (plant) do update set full_sweep = t.full_sweep or excluded.full_sweep, due_at = least(t.due_at, excluded.due_at)
    returning 1)
  select count(*)::integer from ins
$function$;

CREATE OR REPLACE FUNCTION private.schedule_jobs()
 RETURNS void
 LANGUAGE plpgsql
 SET search_path TO 'pg_temp'
AS $function$
declare j record;
begin
  -- pg_cron keys a job by name and user: run as anyone else, every job would be made twice
  if current_user <> 'postgres' then
    raise exception 'run private.schedule_jobs() as postgres, not %', current_user using errcode = '42501';
  end if;
  -- Off :00 and :30 (SOLAR-711): the edge platform is crowded at round minutes, and the reader's
  -- minute starts there. Every-minute jobs stay; jobs every 5 or 15 minutes, hourly or daily, don't
  -- start on a multiple of 5.
  for j in select * from (values
    ('agg-minute-rollup',    '40 4 * * *',         $c$select private.agg_minute_rollup(31)$c$),
    ('alerts',               '* * * * *',          $c$select private.alerts_minute()$c$),
    ('plant-check',          '* * * * *',          $c$select private.plant_checks()$c$),
    ('plant-now',            '* * * * *',          $c$call plants.now_due_run()$c$),
    ('plant-sync',           '* * * * *',          $c$select private.call_fn('plant-jobs', '{"task":"sync"}', 55000)$c$),
    ('temps',                '* * * * *',          $c$select private.call_fn('history', '{"task":"temps"}', 55000)$c$),
    ('billing-delete',       '4-59/5 * * * *',     $c$select billing.delete_due()$c$),
    -- every 3 minutes, 04:01-05:58 UTC (40 calls; was 24 every 5): at 5-10 s a charge one call starts
    -- about 175, so 5,000 due renewals fit one window. 3 minutes, not 2: a call ends inside 150 s, so
    -- two never overlap (SOLAR-719). Its last start is billing.next_run_at's 05:58.
    ('billing-run',          '1-58/3 4-5 * * *',   $c$select private.call_fn('billing/run', '{}', 120000)$c$),
    -- error emails to admin@ by the 28 Nov rules (SOLAR-682), sent directly, not through the owner queue
    ('error-mail',           '* * * * *',          $c$select private.call_fn('error-alert', '{}', 55000)$c$),
    ('ensure-partitions',    '7 3 * * *',          $c$select private.ensure_partitions()$c$),
    ('history',              '* * * * *',          $c$select private.call_fn('history', jsonb_build_object('task', 'queue', 'shard', s.shard, 'shards', s.shards), 60000) from history.shards() s$c$),
    ('history-check',        '6 4,10,16,22 * * *', $c$select private.call_fn('history', '{"task":"check"}', 60000)$c$),
    -- SOLAR-715: each finished day's figures, and the first fill of every past day; off the reader's :00 and :30 (SOLAR-711)
    ('day-energy',           '2-27/5,32-57/5 * * * *', $c$select plants.day_energy_run(300)$c$),
    -- hourly; each plant queued once a local day after 00:10 (history.totals_queue)
    ('history-totals',       '11 * * * *',         $c$select history.totals_queue()$c$),
    ('history-trim',         '20 3 * * *',         $c$select private.call_fn('history', '{"task":"trim"}', 150000)$c$),
    ('history-delete',       '* * * * *',          $c$call private.history_delete_run()$c$),
    ('history-delete-slow',  '7-59/15 * * * *',    $c$call private.history_delete_check()$c$),
    -- 30 s past its minute: on the reader's seconds it held the reader's groups about 10 s (SOLAR-690)
    ('job-check',            '2-59/5 * * * *',     $c$select pg_sleep(30); select private.call_fn('job-check', '{}', 30000)$c$),
    ('reader-watch',         '* * * * *',          $c$call private.reader_watch_minute()$c$),
    ('notify-email',         '* * * * *',          $c$select private.call_fn('notify-email', '{}', 55000)$c$),
    ('notify-push',          '* * * * *',          $c$select private.call_fn('notify-push', '{}', 55000)$c$),
    ('purge-cron-log',       '45 4 * * *',         $c$delete from cron.job_run_details where end_time < now() - make_interval(days => 7)$c$),
    -- SOLAR-757: error reports over 364 days
    ('client-errors-trim', '48 4 * * *',         $c$call private.client_errors_trim()$c$),
    -- SOLAR-794: old rows past their keep
    ('retention-trim',       '53 4 * * *',         $c$call private.retention_trim()$c$),
    -- SOLAR-712: the admin page's numbers; off the other five-minute jobs' minutes
    ('admin-snapshot',       '3-58/5 * * * *',     $c$select private.admin_snapshot_take()$c$),
    -- SOLAR-768: names on links never used, 90 days after their end
    ('plan-link-names',     '51 4 * * *',         $c$select billing.plan_link_names_trim()$c$),
    -- SOLAR-790: each plant's inverter caps and its last two days of blocks, rebuilt from raw
    ('blocks-nightly',       '23 3 * * *',         $c$call plants.blocks_nightly()$c$),
    -- each inverter's hold, worked out once an hour for every reader (SOLAR-790)
    ('holds-hourly',         '47 * * * *',         $c$call private.holds_refresh_all()$c$),
    ('rollup-old-days',      '1-59/5 5-7 * * *',   $c$call private.rollup_old_days(31)$c$),
    -- the next minute's calls at 50 s, ahead of the round-minute crowd (SOLAR-711)
    ('reader',               '* * * * *',          $c$call private.reader_call_minute()$c$)
  ) t(name, sched, cmd) loop
    perform cron.schedule(j.name, j.sched, j.cmd);   -- by name: an existing job is updated in place
  end loop;
  -- the names before SOLAR-681 R16: gone, so no job runs twice
  perform cron.unschedule(jobname) from cron.job where jobname in ('sunsynk-poll', 'sunsynk-recover', 'sunsynk-plant-energy',
    -- SOLAR-794: nothing reads its tables (public.grid_off, private.grid_off_progress, kept for now)
    'grid-off');
end $function$;

-- the jobs: run as postgres, where pg_cron is
do $$ begin
  if current_user = 'postgres' and exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform private.schedule_jobs();
  end if;
end $$;


CREATE OR REPLACE FUNCTION public.history_jobs(p_cmd text, p_args jsonb DEFAULT '{}'::jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  return case p_cmd
    when 'take'      then history.take(coalesce((p_args->>'shard')::int, 0), coalesce((p_args->>'shards')::int, 1))
    when 'renew'     then to_jsonb(history.renew(p_args->>'step', (p_args->>'id')::bigint, (p_args->>'claim')::uuid))
    when 'done'      then history.step_done(p_args->>'step', (p_args->>'id')::bigint, (p_args->>'claim')::uuid,
                                            p_args->>'result', p_args->>'note', now(), (p_args->>'calls')::int)
    when 'next'      then to_jsonb(history.next_due())
    when 'missing'   then coalesce((select jsonb_agg(m.ts order by m.ts) from history.missing((p_args->>'id')::bigint) m), '[]')
    when 'minutes'   then to_jsonb(history.bank_minutes((p_args->>'id')::bigint, (p_args->>'claim')::uuid, p_args->'rows', p_args->>'source'))
    when 'extras'    then to_jsonb(history.bank_extras(p_args->>'step', (p_args->>'id')::bigint, (p_args->>'claim')::uuid,
                                                       p_args->>'sn', p_args->'rows'))
    when 'totals'    then to_jsonb(history.bank_totals((p_args->>'id')::bigint, (p_args->>'claim')::uuid, p_args->'rows', coalesce(p_args->'months', '{}')))
    -- SOLAR-790: a day step's blocks, built from what it banked; each inverter's history hold as of
    -- the day's end (the one rule, private.hold_s)
    when 'blocks'    then to_jsonb(history.build_day((p_args->>'id')::bigint, (p_args->>'claim')::uuid))
    when 'holds'     then coalesce((select jsonb_object_agg(h.sn, h.hold_s)
                                      from private.hold_s((p_args->>'plant')::bigint,
                                                          public.day_start_epoch_tz((p_args->>'day')::date + 1, plants.tz((p_args->>'plant')::bigint)),
                                                          'history') h), '{}')
    when 'check'     then history.check_queue()
    when 'day_months' then history.day_months((p_args->>'plant')::bigint)
    when 'totals_now' then to_jsonb(history.totals_now((p_args->>'plant')::bigint))
    when 'trim_plants' then coalesce((select jsonb_agg(p.id order by p.id) from plants.plant_info p), '[]')
    when 'stuck'     then history.stuck()
    when 'loading'   then to_jsonb(exists (select 1 from history.imports i where i.plant = (p_args->>'plant')::bigint and i.status = 'open'))
    else null
  end;
end $function$;

revoke all on function history.build_day(bigint, uuid, timestamp with time zone) from public, anon, authenticated;
revoke all on function history.block_gap(bigint, date, timestamp with time zone) from public, anon, authenticated;
revoke all on function history.months_missing(bigint, timestamp with time zone) from public, anon, authenticated;


CREATE OR REPLACE FUNCTION history.day_months(p_plant bigint, p_at timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- what a full totals step needs to go on from where the last one stopped (day rows back to the
  -- plant's first month): the first month with solar in the brand's month rows, the months whose
  -- day rows are held (history.month_held), the months with any day row, and whether the recent
  -- months were fetched in the last hour (a step before this one did them)
  select jsonb_build_object(
    'first', (select min(e.period) from public.plant_energy e where e.plant_id = p_plant and e.bucket = 'month' and e.pv_kwh > 0),
    'have', coalesce((select jsonb_agg(m.month order by m.month) from (
                        select date_trunc('month', e.period)::date as month from public.plant_energy e
                         where e.plant_id = p_plant and e.bucket = 'day'
                        union
                        select f.month from history.month_fetches f where f.plant_id = p_plant) m
                       where history.month_held(p_plant, m.month)), '[]'::jsonb),
    'rows', coalesce((select jsonb_agg(distinct date_trunc('month', e.period)::date) from public.plant_energy e
                       where e.plant_id = p_plant and e.bucket = 'day'), '[]'::jsonb),
    'fresh', coalesce((select min(e.synced_at) > p_at - interval '1 hour' from public.plant_energy e
                        where e.plant_id = p_plant and e.bucket = 'day'
                          and e.period >= (date_trunc('month', p_at at time zone plants.tz(p_plant)) - interval '5 months')::date), false))
$function$;

CREATE OR REPLACE FUNCTION history.bank_totals(p_id bigint, p_claim uuid, p_rows jsonb, p_months jsonb DEFAULT '{}'::jsonb, p_at timestamp with time zone DEFAULT now())
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
 SET lock_timeout TO '1s'
 SET statement_timeout TO '10s'
AS $function$
declare pl bigint := history.held('totals', p_id, p_claim, p_at); v bigint; n integer := 0;
begin
  v := (select t.version from history.totals t where t.plant = p_id);
  if jsonb_array_length(coalesce(p_rows, '[]')) > 0 then
    n := public.q_upsert_plant_energy_v2(pl, v, p_rows, p_at);
  end if;
  -- each finished month whose days a full step asked ({"YYYY-MM": days back}; the nightly refresh
  -- sends none): one more fetch (history.month_held)
  insert into history.month_fetches as f (plant_id, month, days, tries, fetched_at)
  select pl, (m.key || '-01')::date, m.value::int, 1, p_at
    from jsonb_each_text(coalesce(p_months, '{}')) m
   where m.key ~ '^\d{4}-\d{2}$' and m.value ~ '^\d+$'
     and (m.key || '-01')::date < date_trunc('month', p_at at time zone plants.tz(pl))::date
  on conflict (plant_id, month) do update
     set days = greatest(f.days, excluded.days), tries = least(f.tries + 1, 32767), fetched_at = excluded.fetched_at;
  return n;
end $function$;

CREATE OR REPLACE FUNCTION history.cost(p_kind text, p_plant bigint, p_grid_only boolean, p_full boolean)
 RETURNS integer
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- the most a step can spend (SOLAR-790 (d)); history.spent hands back what it did not. A day step:
  -- per inverter the web call, then the official fallback (4 calls, 2 more for the strings when
  -- P-pv is empty), and the plant feed twice (the day, and today's for its scale). A call asked once
  -- more after a 5xx or a stale token (api.ts) is not reserved (about 0.1% of calls): spent counts it.
  select case p_kind
           when 'totals' then case when p_full then 17 else 4 end   -- nightly: 2 months, this year (and last in January)
           else greatest(1, (select count(*) from plants.inverter_info i where i.plant_id = p_plant))::integer
                * case when p_kind = 'minutes' then 7 when p_grid_only then 1 else 2 end
                + case when p_kind = 'minutes' then 2 else 0 end
         end
$function$;

CREATE OR REPLACE FUNCTION history.spent(p_shard integer, p_reserved integer, p_calls integer, p_at timestamp with time zone, p_taken timestamp with time zone DEFAULT NULL::timestamp with time zone)
 RETURNS void
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- what a step really spent against what take reserved for it (a reservation covers the worst
  -- case, SOLAR-790 (d)). Ended in the minute it was taken: the difference, so most steps hand most
  -- of it back. Ended in a later minute: some calls may have been made in this one, so all it spent
  -- is counted here as well (the earlier minute keeps its reservation).
  with x as (
    select date_trunc('minute', p_at) as m, coalesce(p_shard, 0) as s,
           case when date_trunc('minute', p_at) = date_trunc('minute', p_taken) then p_calls - coalesce(p_reserved, 0)
                else p_calls end as d
     where p_calls is not null),
  u as (update history.calls hc set calls = greatest(hc.calls + x.d, 0) from x
         where hc.minute = x.m and hc.shard = x.s and x.d <> 0 returning 1)
  insert into history.calls as hc (minute, shard, calls)
  select x.m, x.s, x.d from x where x.d > 0 and not exists (select 1 from u)
  on conflict (minute, shard) do update set calls = hc.calls + excluded.calls
$function$;

CREATE OR REPLACE FUNCTION history.take(p_shard integer DEFAULT 0, p_shards integer DEFAULT 1, p_at timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  cap int := ceil(history.setting('HISTORY_CALLS_PER_MINUTE', 600)::numeric / greatest(p_shards, 1));
  used int;
  used0 int;
  out jsonb := '[]';
  ln uuid;
  r record;
  imp bigint;
  c int;
  cl uuid;
  got boolean;
begin
  if p_shards < 1 or p_shard < 0 or p_shard >= p_shards then
    raise exception 'history.take: shard % of %', p_shard, p_shards;
  end if;
  if p_shard = 0 then perform history.tidy(p_at); end if;
  used := coalesce((select hc.calls from history.calls hc where hc.minute = date_trunc('minute', p_at) and hc.shard = p_shard), 0);
  used0 := used;

  -- the routes and the plants' versions in one statement (one snapshot): a step carries the version
  -- its route was read at, so a route that changes before the write is refused (H8)
  create temp table if not exists _ht_route (plant bigint primary key, account uuid, lane uuid, version bigint) on commit drop;
  truncate _ht_route;
  -- one route per plant first, then this group's logins: a plant two accounts read is in one group
  insert into _ht_route
  select x.plant, x.account, x.lane, x.version from (
    select distinct on (rr.plant) rr.plant, rr.account, rr.lane, p.version
      from billing.reading_routes(p_at) rr
      join plants.login_info l on l.id = rr.lane and l.status = 'ok'
      join plants.plant_info p on p.id = rr.plant
     where not private.history_deleting(rr.plant)
     order by rr.plant,
              exists (select 1 from history.import_accounts ia join history.imports i on i.id = ia.import
                       where i.plant = rr.plant and i.status = 'open' and ia.left_at is null and ia.account = rr.account) desc,
              rr.via_share, rr.since, rr.account, rr.lane) x
   where abs(hashtext(x.lane::text)) % p_shards = p_shard
     and not plants.throttled(x.lane, p_at - interval '2 minutes')
     and not exists (select 1 from history.lanes hl where hl.lane = x.lane and hl.backoff_until > p_at);

  -- the logins in a new order each call, so the share of the cap is not always spent on the same ones
  for ln in select y.lane from (select distinct x.lane from _ht_route x) y order by random() loop
    exit when used >= cap;
    -- a take overlapping this one (a slow call into the next minute) leaves this login alone
    continue when not pg_try_advisory_xact_lock(hashtext('history.lane'), hashtext(ln::text));
    continue when exists (select 1 from history.days d where d.lane = ln and d.status = 'queued' and d.claimed_until > p_at)
               or exists (select 1 from history.totals t where t.lane = ln and t.claimed_until > p_at);
    -- the import this login is walking, when its next step is due; else a new one
    imp := null;
    select i.id into imp from history.imports i join _ht_route x on x.plant = i.plant and x.lane = ln
     where i.status = 'open' and i.started_at is not null and i.next_at <= p_at
       and exists (select 1 from history.import_accounts a where a.import = i.id and a.left_at is null and a.account = x.account)
     order by i.started_at, i.id limit 1;
    if imp is null and not exists (select 1 from history.imports i join _ht_route x on x.plant = i.plant and x.lane = ln
                                    where i.status = 'open' and i.started_at is not null and i.next_at <= p_at + interval '5 seconds'
                                      and exists (select 1 from history.import_accounts a
                                                   where a.import = i.id and a.left_at is null and a.account = x.account)) then
      select i.id into imp from history.imports i join _ht_route x on x.plant = i.plant and x.lane = ln
       where i.status = 'open' and i.started_at is null
         and exists (select 1 from history.import_accounts a where a.import = i.id and a.left_at is null and a.account = x.account)
       order by (select max(o.started_at) from history.imports o join history.import_accounts oa on oa.import = o.id
                  where o.lane = ln and o.id <> i.id
                    and oa.account in (select a.account from history.import_accounts a where a.import = i.id)) nulls first,
                i.requested_at, i.id
       limit 1;
    end if;

    -- the candidates, the one due longest ago first; a hole before totals before an import on a tie
    got := false;
    for r in
      select * from (
        (select 'day' as k, d.id, d.plant, d.kind, d.grid_only, false as full_sweep, d.due_at as due, 0 as pri, d.import
           from history.days d join _ht_route x on x.plant = d.plant and x.lane = ln
          where d.status = 'queued' and d.import is null and d.due_at <= p_at
            and (d.claimed_until is null or d.claimed_until <= p_at)
          order by (d.why = 'gap') desc, d.day desc, (d.kind = 'minutes') desc, d.id limit 1)
        union all
        (select 'totals', t.plant, t.plant, 'totals', false, t.full_sweep, t.due_at, 1, null::bigint
           from history.totals t join _ht_route x on x.plant = t.plant and x.lane = ln
          where t.due_at <= p_at and (t.claimed_until is null or t.claimed_until <= p_at)
          order by t.due_at, t.plant limit 1)
        union all
        (select 'day', d.id, d.plant, d.kind, d.grid_only, false, coalesce((select i.next_at from history.imports i where i.id = d.import), d.due_at), 2, d.import
           from history.days d
          where imp is not null and d.import = imp and d.status = 'queued' and d.due_at <= p_at
            and (d.claimed_until is null or d.claimed_until <= p_at)
          order by d.day desc, (d.kind = 'minutes') desc, d.id limit 1)) cand
      order by due, pri
    loop
      c := history.cost(r.kind, r.plant, r.grid_only, r.full_sweep);
      -- within the group's share: a step that does not fit gives way to this login's next one; the
      -- first step of a minute always goes, so a dear one (kWh totals, many inverters) is never
      -- shut out (the logins come in a new order each call)
      continue when used > 0 and used + c > cap;
      cl := gen_random_uuid();
      if r.k = 'day' then
        -- the import first, then the day (one lock order with step_done and stop: import, then day)
        if r.import is not null then
          update history.imports set started_at = coalesce(started_at, p_at), next_at = coalesce(next_at, p_at), lane = ln
           where id = r.import and status = 'open';
        end if;
        update history.days d set claim = cl, claimed_until = p_at + interval '90 seconds', lane = ln, calls = c, shard = p_shard, taken_at = p_at,
                                  version = (select x.version from _ht_route x where x.plant = d.plant)
         where d.id = r.id and d.status = 'queued' and (d.claimed_until is null or d.claimed_until <= p_at);
      else
        update history.totals t set claim = cl, claimed_until = p_at + interval '90 seconds', lane = ln, calls = c, shard = p_shard, taken_at = p_at,
                                    version = (select x.version from _ht_route x where x.plant = t.plant)
         where t.plant = r.id and (t.claimed_until is null or t.claimed_until <= p_at);
      end if;
      continue when not found;   -- another run took or closed it in the meantime
      used := used + c;
      got := true;
      out := out || jsonb_build_array((
        select jsonb_build_object(
          'step', r.k, 'id', r.id, 'claim', cl, 'plant', r.plant, 'version', x.version, 'kind', r.kind,
          'day', d.day, 'why', d.why, 'tries', coalesce(d.tries, 0), 'grid_only', r.grid_only, 'full', r.full_sweep, 'calls', c,
          -- the plant feed fills what inverter history cannot, for the days it still holds (H11)
          'feed', coalesce(d.why <> 'import' or d.day >= (p_at at time zone plants.tz(r.plant))::date - 13, false),
          'timezone', plants.tz(r.plant), 'brand', p.brand, 'vendor_plant_id', p.vendor_id,
          'login', jsonb_build_object('id', l.id, 'user_id', l.user_id, 'username', l.username, 'brand', l.brand,
                                      'access_token', tk.access_token, 'access_expires_at', tk.access_expires_at))
          from _ht_route x
          join plants.plant_info p on p.id = x.plant
          join plants.login_info l on l.id = ln
          join plants.login_tokens tk on tk.id = l.id
          left join history.days d on r.k = 'day' and d.id = r.id
         where x.plant = r.plant));
      exit;   -- one step per login
    end loop;
  end loop;
  insert into history.calls as hc (minute, shard, calls) values (date_trunc('minute', p_at), p_shard, used - used0)
  on conflict (minute, shard) do update set calls = hc.calls + excluded.calls;
  if p_shard = 0 then
    perform billing.heartbeat('history', p_at, jsonb_build_object('handed_out', jsonb_array_length(out)));
  end if;
  return out;
end $function$;

CREATE OR REPLACE FUNCTION history.step_done(p_step text, p_id bigint, p_claim uuid, p_result text, p_note text DEFAULT NULL::text, p_at timestamp with time zone DEFAULT now(), p_calls integer DEFAULT NULL::integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  d history.days;
  t history.totals;
  imp bigint;
  wait_s int;
  pace int;
  done_n int;
  total_n int;
  nxt timestamptz;
begin
  if p_result not in ('ok', 'failed', 'throttled', 'wait', 'refused') then
    raise exception 'history.step_done: unknown result %', p_result;
  end if;
  if p_step = 'totals' then
    select * into t from history.totals where plant = p_id for update;
    if not found then return jsonb_build_object('status', 'gone'); end if;
    if t.claim is distinct from p_claim or t.claimed_until <= p_at then return jsonb_build_object('status', 'not_yours'); end if;
    perform history.spent(t.shard, t.calls, p_calls, p_at, t.taken_at);
    if p_result = 'throttled' then perform history.back_off(t.lane, p_at); end if;
    if p_result = 'ok' or (p_result = 'failed' and t.tries + 1 >= 3) then
      if p_result = 'ok' then perform history.lane_ok(t.lane); end if;
      delete from history.totals where plant = p_id;
      return jsonb_build_object('status', case when p_result = 'ok' then 'done' else 'given_up' end);
    end if;
    update history.totals
       set claim = null, claimed_until = null, note = coalesce(p_note, note),
           tries = tries + case when p_result = 'failed' then 1 else 0 end,
           due_at = p_at + case p_result when 'failed' then interval '1 minute' when 'wait' then interval '5 minutes' else interval '0' end
     where plant = p_id;
    return jsonb_build_object('status', 'queued');
  end if;

  imp := (select x.import from history.days x where x.id = p_id);
  if imp is not null then perform 1 from history.imports where id = imp for update; end if;
  select * into d from history.days where id = p_id for update;
  if not found or d.status <> 'queued' then return jsonb_build_object('status', coalesce(d.status, 'gone')); end if;
  if d.claim is distinct from p_claim or d.claimed_until <= p_at then return jsonb_build_object('status', 'not_yours'); end if;
  perform history.spent(d.shard, d.calls, p_calls, p_at, d.taken_at);
  -- SOLAR-778: an import day still waiting for inverter serials a day after the import started gives
  -- up, so an import that can't finish closes and the plant no longer reads "Setting up" for good.
  -- The 6-hourly check still queues the last 14 days' holes if serials turn up later.
  if p_result = 'wait' and exists (select 1 from history.imports i
                                    where i.id = d.import and i.started_at < p_at - interval '24 hours')
     -- serials the reader stored since the step looked: the day runs on its next try instead
     and not exists (select 1 from public.plant_inverters(d.plant)) then
    p_result := 'failed';
    p_note := coalesce(p_note, 'no inverter serials') || '; gave up after 24 h';
    d.tries := 2;
  end if;

  if p_result = 'throttled' then
    wait_s := history.back_off(d.lane, p_at);
    update history.days set claim = null, claimed_until = null, due_at = p_at + make_interval(secs => wait_s) where id = p_id;
  elsif p_result in ('wait', 'refused') then
    update history.days set claim = null, claimed_until = null, note = coalesce(p_note, note),
                            due_at = p_at + case when p_result = 'wait' then interval '5 minutes' else interval '1 minute' end
     where id = p_id;
    -- the plant waits, not just this day: its other days would meet the same answer
    update history.imports set next_at = p_at + case when p_result = 'wait' then interval '5 minutes' else interval '1 minute' end
     where id = d.import and status = 'open';
    return jsonb_build_object('status', 'queued');
  elsif p_result = 'failed' and d.tries + 1 < 3 then
    -- an extras day that lost only the grid endpoint: the next try asks that one alone (H12)
    update history.days set claim = null, claimed_until = null, tries = tries + 1, note = p_note, due_at = p_at + interval '1 minute',
                            grid_only = grid_only or coalesce(p_note like 'grid only:%', false)
     where id = p_id;
  else
    if p_result = 'ok' then perform history.lane_ok(d.lane); end if;
    update history.days set status = case when p_result = 'ok' then 'done' else 'given_up' end,
                            note = coalesce(p_note, note), claim = null, claimed_until = null, closed_at = p_at
     where id = p_id;
  end if;

  -- a refill day closed: "Fetching missing readings" and the gaps turn at once (SOLAR-705 D5)
  if d.why = 'gap' and p_result in ('ok', 'failed') then perform plants.now_save(d.plant, greatest(p_at, clock_timestamp()), true); end if;

  if d.import is not null then
    select count(*) filter (where x.status <> 'queued'), count(*) into done_n, total_n from history.days x where x.import = d.import;
    if done_n = total_n then
      update history.imports set status = 'done', finished_at = p_at, next_at = null where id = d.import and status = 'open';
    else
      -- spread evenly (H4): the last step starts no earlier than the pace after the first
      select coalesce(min(a.pace_s), 0) into pace from history.import_accounts a where a.import = d.import and a.left_at is null;
      select greatest(i.started_at + make_interval(secs => pace::numeric * done_n / greatest(total_n - 1, 1)),
                      (select min(x.due_at) from history.days x where x.import = d.import and x.status = 'queued'))
        into nxt from history.imports i where i.id = d.import;
      update history.imports set next_at = greatest(nxt, p_at) where id = d.import and status = 'open';
    end if;
  end if;
  return jsonb_build_object('status', (select x.status from history.days x where x.id = p_id),
                            'next_at', (select i.next_at from history.imports i where i.id = d.import));
end $function$;

CREATE OR REPLACE PROCEDURE private.history_delete_run(IN p_cap interval DEFAULT '00:00:45'::interval, IN p_batch integer DEFAULT 5000)
 LANGUAGE plpgsql
AS $procedure$  -- no SET clause: a procedure with one cannot COMMIT
declare
  started timestamptz := clock_timestamp();
  q record;
  c record;
  t text;
  k text;
  n bigint;
  pass_rows bigint;
  t0 timestamptz;
  got boolean;
  no_fence boolean := false;
  busy bigint[] := '{}';   -- plants whose last step met a lock: the next run takes them
  details jsonb;
begin
  if not private.jobs_on() then return; end if;   -- a restored copy deletes nothing (0339)
  -- one run at a time; a session lock, as each commit lets transaction locks go
  if not pg_try_advisory_lock(8, 6590) then return; end if;

  <<plants>>
  loop
    exit when clock_timestamp() - started > p_cap;
    -- without the fence this run, only plants already fenced
    select * into q from private.history_delete_queue where (not no_fence or fenced_at is not null)
       and plant_id <> all (busy)
     order by queued_at, plant_id limit 1;
    exit when not found;

    -- the writers with no version check that began before the plant was listed end first;
    -- try, never queue for it (a queued take would stall every writer behind it)
    if q.fenced_at is null then
      t0 := clock_timestamp();
      got := false;
      for i in 1..50 loop
        if pg_try_advisory_xact_lock(8, 659) then got := true; exit; end if;
        perform pg_sleep(0.1);
      end loop;
      if not got then no_fence := true; continue; end if;
      update private.history_delete_queue
         set fenced_at = clock_timestamp(), wait_ms = wait_ms + round(extract(epoch from clock_timestamp() - t0) * 1000)
       where plant_id = q.plant_id;
      commit;
    end if;

    pass_rows := 0;
    -- raw minutes: one day partition at a time
    for c in select ch.oid::regclass::text as rel, pa.relname as parent
               from pg_inherits i join pg_class ch on ch.oid = i.inhrelid join pg_class pa on pa.oid = i.inhparent
              where i.inhparent in ('public.readings'::regclass, 'public.strings'::regclass)
              order by pa.relname, ch.relname loop
      loop
        exit plants when clock_timestamp() - started > p_cap;
        t0 := clock_timestamp();
        begin
          execute format('delete from %s where ctid = any (array(select ctid from %s where plant_id = $1 limit $2))', c.rel, c.rel)
            using q.plant_id, p_batch;
          get diagnostics n = row_count;
        exception when undefined_table then
          n := 0;   -- the nightly rollup dropped the day meanwhile
        end;
        update private.history_delete_queue
           set raw_ms = raw_ms + round(extract(epoch from clock_timestamp() - t0) * 1000),
               counts = counts || jsonb_build_object(c.parent, coalesce((counts->>c.parent)::bigint, 0) + n)
         where plant_id = q.plant_id;
        commit;
        pass_rows := pass_rows + n;
        exit when n < p_batch;
      end loop;
    end loop;

    -- a rollup slice that read the raw rows before they went ends first, so its 5-minute
    -- rows are there to delete below (it holds (8, 651) exclusive; nothing is locked here).
    -- Tried, not waited for: the run keeps to its cap; the next run carries on.
    t0 := clock_timestamp();
    got := false;
    for i in 1..50 loop
      if pg_try_advisory_xact_lock_shared(8, 651) then got := true; exit; end if;
      perform pg_sleep(0.1);
    end loop;
    exit plants when not got;
    update private.history_delete_queue set wait_ms = wait_ms + round(extract(epoch from clock_timestamp() - t0) * 1000)
     where plant_id = q.plant_id;
    commit;

    -- sources before what is made from them
    foreach t in array array['public.agg_minute', 'public.inverter_history', 'public.readings_5m', 'public.strings_5m',
                             'public.agg_5m', 'public.inverter_history_5m', 'public.plant_energy', 'public.grid_off',
                             'private.gaps', 'private.grid_off_progress', 'plants.day_energy', 'plants.inverter_5m',
                             'plants.string_5m', 'plants.plant_5m', 'plants.day_checks', 'plants.inverter_holds', 'history.month_fetches',
                             'history.totals_days'] loop
      k := split_part(t, '.', 2);
      loop
        exit plants when clock_timestamp() - started > p_cap;
        t0 := clock_timestamp();
        execute format('delete from %s where ctid = any (array(select ctid from %s where plant_id = $1 limit $2))', t, t)
          using q.plant_id, p_batch;
        get diagnostics n = row_count;
        update private.history_delete_queue
           set rest_ms = rest_ms + round(extract(epoch from clock_timestamp() - t0) * 1000),
               counts = counts || jsonb_build_object(k, coalesce((counts->>k)::bigint, 0) + n)
         where plant_id = q.plant_id;
        commit;
        pass_rows := pass_rows + n;
        exit when n < p_batch;
      end loop;
    end loop;

    -- a whole pass found nothing: the last step takes the settings of a plant nobody keeps
    -- (SOLAR-749; plants.purge looks again, under the plant's lock), then it is done
    update private.history_delete_queue set passes = passes + 1 where plant_id = q.plant_id;
    if pass_rows = 0 then
      begin
        details := plants.purge(q.plant_id);
      exception when lock_not_available or deadlock_detected then
        busy := busy || q.plant_id;
      end;
    end if;
    if pass_rows = 0 and q.plant_id <> all (busy) then
      insert into private.history_delete_log (plant_id, caller, timeout, wait_ms, raw_ms, rest_ms, counts)
      select plant_id, 'worker', current_setting('statement_timeout', true), wait_ms, raw_ms, rest_ms, counts || coalesce(details, '{}')
        from private.history_delete_queue where plant_id = q.plant_id;
      delete from private.history_delete_queue where plant_id = q.plant_id;
    end if;
    commit;
  end loop;

  perform pg_advisory_unlock(8, 6590);
end $procedure$;

CREATE OR REPLACE FUNCTION private.upload_hold(p_plant bigint, p_to bigint, p_source text DEFAULT 'live'::text)
 RETURNS TABLE(sn text, hold_s integer, gaps integer)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  -- How long a row of each inverter holds, for every reader that turns rows into time (SOLAR-785):
  -- loggers upload every 1, 2, 5, 10 minutes or other, and some jitter (a 1-minute logger with a
  -- 6-minute gap now and then, or one switching between ~1 and ~2 minutes). The 95th percentile of
  -- its gaps in the 24 h before p_to (gaps of 30 s to 1 h; a longer one is an outage, not the pace),
  -- times 1.25 for a late one, kept to 120-900 s (a 30-s logger still fills its own minute; no hold
  -- reaches past the readers' 15-minute look back). Until 50 gaps are seen it is not learned: 360 s
  -- (toMinutes' HOLD_S), or more when the 2 or more gaps seen so far say so (a new 10-minute logger is
  -- not late between its uploads; SOLAR-790).
  -- Copied rows (a skipped minute repeats the last upload) share its device time, so only fresh
  -- uploads count; past the hold, time is not known.
  -- p_source: 'live', the gaps between fresh uploads (the readings' device times), for rows the
  -- poller writes; 'history', the gaps between the brand's history samples. A row then holds to the
  -- next one, at most this long, so a real outage gap is not filled. gaps: how many it was measured on.
  with g as (
    select x.sn, x.t - lag(x.t) over (partition by x.sn order by x.t) as gap
      from (select distinct r.sn, extract(epoch from private.device_ts(r.device_time))::bigint as t
              from public.readings r
             where p_source = 'live'
               and r.plant_id = p_plant and r.ts >= p_to - 86400 and r.ts < p_to
               and private.device_ts(r.device_time) is not null) x
    union all
    select h.sn, h.ts - lag(h.ts) over (partition by h.sn order by h.ts)
      from public.inverter_history h
     where p_source = 'history'
       and h.plant_id = p_plant and h.ts >= p_to - 86400 and h.ts < p_to
       -- the samples the blocks hold (plants.blocks_build hr): a temperature-only row is not a sample
       and (h.pv_w is not null or h.load_w is not null or h.grid_w is not null or h.batt_w is not null
            or h.grid_v is not null or h.grid_fac_hz is not null)
  ),
  m as (
    select g.sn, least(greatest(round(1.25 * percentile_cont(0.95) within group (order by g.gap)), 120), 900)::integer as hold_s,
           count(*)::integer as n
      from g where g.gap between 30 and 3600 group by g.sn
  )
  select s.sn,
         coalesce((select case when m.n >= 50 then m.hold_s else greatest(m.hold_s, 360) end from m where m.sn = s.sn and m.n >= 2), 360),
         coalesce((select m.n from m where m.sn = s.sn), 0)
    from (select i.sn from plants.inverter_info i where i.plant_id = p_plant union select m.sn from m) s
$function$;

commit;
