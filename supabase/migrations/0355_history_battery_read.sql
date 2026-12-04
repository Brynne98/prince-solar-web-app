-- SOLAR-787: history minutes take SunSynk's own battery power (web host P-bat) where every
-- inverter has it. Where one has none (official host, or a day older than the web host keeps)
-- the battery is still worked out as pv + grid - load, which counts the inverter's own losses
-- as charging; those minutes are now marked: agg_minute.batt_calc = true, false on P-bat minutes. Null
-- everywhere else (poller rows, the plant feed, rows banked before this). Adding a nullable column rewrites no row.
--   public.q_insert_recovered: writes batt_calc from the row: false on a minute of P-bat (a reading in
--     the plant's stored sign, which batt_sign_detect turns round with the rest), null from the plant feed.
-- The same web-host call now also brings battery temperature and volts, grid L1 volts, the relay
-- status and the Import / Export kWh counters, banked per inverter in public.inverter_history
-- (new nullable columns; public.q_insert_inverter_history writes them). Raw only: the 31-day
-- rollup does not keep them yet (SOLAR-790's blocks will).
--   public.batt_sign_detect: a decision that turns the sign also turns P-bat history minutes
--     (batt_calc false), whenever banked: a new plant's import runs before any decision.
-- Going back: the three functions in their last migration; drop the columns.

begin;
set local lock_timeout = '5s';

alter table public.agg_minute add column if not exists batt_calc boolean;
comment on column public.agg_minute.batt_calc is
  'true: batt_w worked out from the balance (pv + grid - load) on a history-filled minute, not read (SOLAR-787)';
alter table public.inverter_history
  add column if not exists batt_c real, add column if not exists batt_v real, add column if not exists grid_v real,
  add column if not exists relay smallint, add column if not exists import_kwh real, add column if not exists export_kwh real;

CREATE OR REPLACE FUNCTION public.q_insert_recovered(p_plant bigint, p_rows jsonb, p_source text DEFAULT 'plantfeed'::text)
 RETURNS integer
 LANGUAGE plpgsql
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare n integer;
begin
  if p_source not in ('plantfeed', 'invhistory') then
    raise exception 'q_insert_recovered: unknown source %', p_source;
  end if;
  with ins as (
    insert into public.agg_minute (plant_id, ts, pv_w, load_w, batt_w, grid_w, soc, source, batt_calc)
    select p_plant, (r->>'ts')::bigint,
           nullif(r->>'pv_w','')::integer,   nullif(r->>'load_w','')::integer,
           nullif(r->>'batt_w','')::integer, nullif(r->>'grid_w','')::integer,
           nullif(r->>'soc','')::integer,    p_source,
           (r->>'batt_calc')::boolean
      from jsonb_array_elements(p_rows) r
    on conflict (plant_id, ts) do update
      set pv_w = excluded.pv_w, load_w = excluded.load_w, batt_w = excluded.batt_w,
          grid_w = excluded.grid_w, soc = excluded.soc, source = excluded.source,
          batt_calc = excluded.batt_calc
      where agg_minute.source = 'poller_partial'
    returning 1)
  select count(*) into n from ins;
  return n;
end $function$;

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
           max(nullif(r->>'exp', '')::real)   as export_kwh
      from jsonb_array_elements(p_rows) r
     where (r->>'ts') ~ '^\d+$'
     group by 1
  ),
  ins as (
    insert into public.inverter_history as h (plant_id, sn, ts, ac_c, dc_c, vac_v, fac_hz, grid_fac_hz,
                                              batt_c, batt_v, grid_v, relay, import_kwh, export_kwh)
    select p_plant, p_sn, ts, ac_c, dc_c, vac_v, fac_hz, grid_fac_hz, batt_c, batt_v, grid_v, relay, import_kwh, export_kwh from src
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
          plant_id    = excluded.plant_id
      where (h.plant_id, h.ac_c, h.dc_c, h.vac_v, h.fac_hz, h.grid_fac_hz, h.batt_c, h.batt_v, h.grid_v, h.relay, h.import_kwh, h.export_kwh)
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
             coalesce(excluded.export_kwh,  h.export_kwh))
    returning 1)
  select count(*) into n from ins;
  return n;
end $function$;

CREATE OR REPLACE FUNCTION public.batt_sign_detect(p_plant bigint, p_default text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
declare
  cur      record;
  votes_c  int;
  votes_d  int;
  detected text;
  used     text;
  since    bigint;
  n_read   int := 0;
  n_agg    int := 0;
  n_r5     int := 0;
  n_a5     int := 0;
begin
  -- the nightly rollup is working: decide on a later poll (SOLAR-651). First, before
  -- the vote reads readings, so this never waits for the key holding a table lock.
  if not pg_try_advisory_xact_lock_shared(8, 651) then
    return jsonb_build_object('plant', p_plant, 'skipped', 'rollup busy');
  end if;
  select batt_positive_means, batt_sign_source, batt_sign_updated_at into cur
    from public.plant_config where plant_id = p_plant;
  if cur.batt_sign_source = 'user' then
    return jsonb_build_object('plant', p_plant, 'skipped', 'user override');
  end if;

  -- Half an hour apart, same inverter, real (not carried) rows, battery working
  -- hard enough that SoC must move a whole percent, and power keeping one sign
  -- for the whole window. (A 26 kWh pack at 900 W moves ~0.6 %/10 min, which an
  -- integer SoC cannot show; 30 min is the shortest window that always can.)
  -- By time, not by row: a 5-minute uploader has a real row every ~5 min, so the row 30 back
  -- was ~150 min back and never voted (SOLAR-786). The earlier row: the newest 28-35 min back;
  -- the power's sign must not change from that row on (k counts each inverter's sign changes),
  -- and the span needs 6 real rows with no gap over 10 min, so samples with an unseen stretch
  -- between them don't vote.
  with r0 as (
    select sn, ts, batt_soc, batt_power_w,
           sign(batt_power_w) is distinct from lag(sign(batt_power_w)) over (partition by sn order by ts) as ch,
           ts - lag(ts) over (partition by sn order by ts) as gap
      from public.readings
     where plant_id = p_plant
       and ts > extract(epoch from now())::bigint - 86400
       and not carried
       and batt_soc between 1 and 100
       and batt_power_w is not null
  ),
  r1 as (
    select sn, ts, batt_soc, batt_power_w, gap,
           count(*) filter (where ch) over (partition by sn order by ts rows unbounded preceding) as k
      from r0
  ),
  r as (
    select sn, ts, batt_soc, batt_power_w, k,
           last_value(batt_soc) over b as soc0,
           last_value(ts)       over b as ts0,
           last_value(k)        over b as k0,
           count(*)             over w as n_span,
           max(gap)             over w as max_gap
      from r1
    window b as (partition by sn order by ts range between 2100 preceding and 1700 preceding),
           w as (partition by sn order by ts range between 2100 preceding and current row)
  ),
  v as (
    select case when batt_power_w > 0 and batt_soc > soc0 then 'charging'
                when batt_power_w < 0 and batt_soc < soc0 then 'charging'
                when batt_power_w > 0 and batt_soc < soc0 then 'discharging'
                when batt_power_w < 0 and batt_soc > soc0 then 'discharging' end as vote
      from r
     where ts0 is not null and ts - ts0 between 1700 and 2100
       and abs(batt_power_w) >= 200 and k = k0 and n_span >= 6 and max_gap <= 600
       and abs(batt_soc - soc0) >= 1
  )
  select count(*) filter (where vote = 'charging'), count(*) filter (where vote = 'discharging')
    into votes_c, votes_d from v where vote is not null;

  if votes_c + votes_d < 6 then
    return jsonb_build_object('plant', p_plant, 'votes', jsonb_build_object('charging', votes_c, 'discharging', votes_d), 'decided', false);
  end if;
  if votes_c >= 9 * votes_d then detected := 'charging';
  elsif votes_d >= 9 * votes_c then detected := 'discharging';
  else
    return jsonb_build_object('plant', p_plant, 'votes', jsonb_build_object('charging', votes_c, 'discharging', votes_d), 'decided', false, 'reason', 'split');
  end if;

  -- What the poller has been assuming for rows since the last decision.
  used := coalesce(cur.batt_positive_means, p_default);
  since := coalesce(extract(epoch from cur.batt_sign_updated_at)::bigint, 0);

  if detected is distinct from used then
    update public.readings set batt_w = -batt_w
     where plant_id = p_plant and ts >= since and batt_w is not null;
    get diagnostics n_read = row_count;
    -- raw days the rollup already started hold 5-minute rows of the old sign: redo this plant
    update private.rollup_progress
       set redo = array(select distinct unnest(redo || p_plant))
     where parent = 'readings' and next_ts > lo and since < hi;
    update public.agg_minute set batt_w = -batt_w
     where plant_id = p_plant and ts >= since and source in ('poller', 'poller_partial') and batt_w is not null;
    get diagnostics n_agg = row_count;
    -- minutes of the brand's battery reading (P-bat), banked from history in the sign then stored
    -- (SOLAR-787), whenever they were banked: the import of a new plant runs before any decision
    update public.agg_minute set batt_w = -batt_w
     where plant_id = p_plant and source = 'invhistory' and batt_calc = false and batt_w is not null;
    -- days already rolled up, raw rows gone, hold the old sign too (SOLAR-786): their 5-minute
    -- rows turn round. Only a slot with no raw row left: a day still raw is redone above.
    update public.readings_5m f
       set batt_w_avg = -f.batt_w_avg, batt_w_min = -f.batt_w_max, batt_w_max = -f.batt_w_min,
           batt_pos_w_avg = f.batt_neg_w_avg, batt_neg_w_avg = f.batt_pos_w_avg
     where f.plant_id = p_plant and f.ts >= since
       and not exists (select 1 from public.readings x
                        where x.plant_id = p_plant and x.sn = f.sn and x.ts >= f.ts and x.ts < f.ts + 300);
    get diagnostics n_r5 = row_count;
    -- the plant's 5-minute rows with no minutes left, only those known to hold none of the brand's
    -- refill minutes (theirs come from the balance, not the poller): n_refill 0, or unknown with
    -- every minute the poller's
    update public.agg_5m f
       set batt_w_avg = -f.batt_w_avg, batt_w_min = -f.batt_w_max, batt_w_max = -f.batt_w_min,
           batt_pos_w_avg = f.batt_neg_w_avg, batt_neg_w_avg = f.batt_pos_w_avg
     where f.plant_id = p_plant and f.ts >= since and (f.n_refill = 0 or (f.n_refill is null and f.n_poller = f.n))
       and not exists (select 1 from public.agg_minute x
                        where x.plant_id = p_plant and x.ts >= f.ts and x.ts < f.ts + 300);
    get diagnostics n_a5 = row_count;
  end if;

  update public.plant_config
     set batt_positive_means = detected, batt_sign_source = 'detected', batt_sign_updated_at = now()
   where plant_id = p_plant;

  return jsonb_build_object('plant', p_plant, 'detected', detected, 'was', used,
                            'votes', jsonb_build_object('charging', votes_c, 'discharging', votes_d),
                            'flipped', jsonb_build_object('readings', n_read, 'agg', n_agg, 'readings_5m', n_r5, 'agg_5m', n_a5),
                            'decided', true);
end $function$;

commit;
