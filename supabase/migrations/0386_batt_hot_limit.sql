-- SOLAR-808: one battery-hot limit, plants.batt_hot_c (45 C). plants.batt_temp_word judges by it; the
-- hot alert carries it (limitC) and its words ("Notices start above 45 °C", "Over 45°C") read it.
-- Alerts queued before carry it too.
-- The export (public.api_export): one row per 5-minute block from plants.block_rows and plants.plant_5m,
-- as the figures read them, with a kWh column after each power column.
-- Going back: batt_temp_word and email_plant_apply as 0370 left them; api_export as 0204 left it;
-- drop plants.batt_hot_c.

begin;
set local lock_timeout = '5s';

CREATE OR REPLACE FUNCTION plants.batt_hot_c()
 RETURNS double precision
 LANGUAGE sql
 IMMUTABLE
AS $function$
  -- SOLAR-808: the one battery-hot limit (C): plants.batt_temp_word judges by it, and the hot alert
  -- carries it (limitC) for its words. No search_path, so it inlines
  select 45::float8
$function$;
;

CREATE OR REPLACE FUNCTION plants.batt_temp_word(p double precision)
 RETURNS text
 LANGUAGE sql
 IMMUTABLE
AS $function$
  -- SOLAR-794: hot over plants.batt_hot_c (45 C), cold under 5 C, else null; the app, the alert and
  -- the hot-days count. No search_path, so it inlines
  select case when plants.batt_temp(p) > plants.batt_hot_c() then 'hot' when plants.batt_temp(p) < 5 then 'cold' end
$function$;
;

CREATE OR REPLACE FUNCTION private.email_plant_apply(p_plant bigint, p_ts bigint, f jsonb)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
declare
  s private.plant_alert_state;
  present boolean := (f->>'present')::boolean;
  dev bigint := (f->>'dev')::bigint;
  temp numeric := (f->>'temp')::numeric;
  spread numeric := (f->>'spread')::numeric;
  k text;
  off jsonb;                                                                     -- 0164
begin
  insert into private.plant_alert_state (plant_id) values (p_plant) on conflict do nothing;
  select * into s from private.plant_alert_state where plant_id = p_plant for update;
  if s.stepped_ts is not null and p_ts <= s.stepped_ts then return; end if;

  -- Grid. Unknown minutes (no voltage reported) are skipped. Off and back each on the first
  -- known minute that says so (SOLAR-727; was 3 minutes off, 5 back).
  if present is not null then
    if present is distinct from s.grid_run_on then
      s.grid_run_on := present; s.grid_run_n := 1; s.grid_run_start := p_ts;
    else
      s.grid_run_n := s.grid_run_n + 1;
    end if;
    if s.grid_on is distinct from s.grid_run_on
       and s.grid_run_n >= 1 then
      if s.grid_on is null then
        null;                                       -- first state seen: taken silently
      elsif not s.grid_run_on then
        -- G4 (SOLAR-705): never for an off-grid plant, or one with "Uses the grid" off
        if not exists (select 1 from plants.now n where n.plant = p_plant
                        and (n.answer->'grid'->>'kind' = 'off_grid' or n.answer->'grid'->>'uses' = 'false')) then
          k := 'grid_down:' || p_plant || ':' || s.grid_run_start;
          off := private.grid_off_start(p_plant, s.grid_run_start);                    -- 0164
          perform private.email_enqueue_plant(p_plant, 'grid_down', k, off || jsonb_build_object(   -- 0164
            'chargePct', (select round(a.soc)::int from public.agg_minute a
                           where a.plant_id = p_plant and a.ts between p_ts - 600 and p_ts and a.soc is not null
                           order by a.ts desc limit 1)));
          s.grid_off_key := k;
          s.grid_run_start := (off->>'since')::bigint;                                 -- 0164: grid back counts from here
        end if;
      elsif s.grid_off_key is not null then
        perform private.email_enqueue_plant(p_plant, 'grid_back', 'grid_back:' || p_plant || ':' || s.grid_since,
          jsonb_build_object('since', s.grid_since, 'at', s.grid_run_start), s.grid_off_key);
        s.grid_off_key := null;
      end if;
      s.grid_on := s.grid_run_on; s.grid_since := s.grid_run_start;
    end if;
  end if;

  -- Readings: SunSynk's own clock, the newest device_time on the plant this minute.
  -- While stale, back on the first new reading (SOLAR-727, was 15 min of steady readings).
  -- new_ts: the minute it reached us, which the sweep counts from.
  if dev is not null and dev > coalesce(s.last_dev, 0) then
    if s.stale then
      if s.stale_key is not null then
        perform private.email_enqueue_plant(p_plant, 'logger_back', 'logger_back:' || substr(s.stale_key, 14),
          jsonb_build_object('since', split_part(s.stale_key, ':', 3)::bigint, 'at', dev), s.stale_key);
      end if;
      s.stale := false; s.stale_key := null; s.stale_clear_at := null;
    end if;
    s.last_dev := dev;
    s.new_ts := p_ts;
  end if;

  -- Battery temperature: the hottest inverter this minute, hot by plants.batt_temp_word (over 45 C,
  -- unrounded, as the app shows it), on the first such minute. Ends on the first minute at 43 C or below
  -- (SOLAR-727; was 3 minutes in a row, and 15 min at 43 C).
  if (f->>'has_batt')::boolean and temp is not null then
    s.hot_run_n := case when plants.batt_temp_word(temp::float8) is distinct from 'hot' then 0
                        when p_ts - coalesce(s.hot_at, 0) <= 120 then s.hot_run_n + 1 else 1 end;
    s.hot_temp := round(temp); s.hot_at := p_ts;
    if not s.hot and s.hot_run_n >= 1 then
      s.hot := true; s.hot_since := p_ts; s.hot_n := 1; s.hot_sent_at := now(); s.hot_clear_at := null;
      perform private.email_enqueue_plant(p_plant, 'batt_hot', 'batt_hot:' || p_plant || ':' || s.hot_since || ':1',
        jsonb_build_object('at', p_ts, 'tempC', round(temp), 'limitC', plants.batt_hot_c()));
    elsif s.hot and temp <= 43 then
      s.hot_clear_at := coalesce(s.hot_clear_at, p_ts);
      if true then                                -- SOLAR-727: no 15 min wait
        perform private.email_enqueue_plant(p_plant, 'batt_hot_back', 'batt_hot_back:' || p_plant || ':' || s.hot_since,
          jsonb_build_object('since', s.hot_since, 'at', s.hot_clear_at, 'tempC', round(temp)),
          'batt_hot:' || p_plant || ':' || s.hot_since || ':1');
        s.hot := false; s.hot_clear_at := null;
      end if;
    elsif s.hot then
      s.hot_clear_at := null;
    end if;
  end if;

  -- Charge spread between inverters' own batteries: uneven on the first minute 10 points
  -- apart, even on the first under 8 (SOLAR-727; was 60 min and 15 min).
  if (f->>'has_batt')::boolean and not (f->>'shared')::boolean then
    if spread is not null then
      if spread >= 10 then
        s.drift_run_start := coalesce(s.drift_run_start, p_ts);
        s.drift_clear_at := null;
        s.drift_banks := (select jsonb_agg(jsonb_build_object('name', coalesce(nullif(m.alias, ''), 'Inverter ' || r.sn),
                                                              'chargePct', round(r.batt_soc)::int) order by m.ord nulls last, r.sn)
                            from public.readings r left join plants.meta_info m on m.sn = r.sn
                           where r.plant_id = p_plant and r.ts = p_ts and r.batt_soc between 1 and 100);
        if not s.drift then
          s.drift := true; s.drift_since := s.drift_run_start; s.drift_n := 1; s.drift_sent_at := now();
          perform private.email_enqueue_plant(p_plant, 'bank_drift', 'bank_drift:' || p_plant || ':' || s.drift_since || ':1',
            jsonb_build_object('since', s.drift_since, 'banks', s.drift_banks));
        end if;
      else
        s.drift_run_start := null;
        if s.drift and spread < 8 then
          s.drift_clear_at := coalesce(s.drift_clear_at, p_ts);
          if true then                            -- SOLAR-727: no 15 min wait
            perform private.email_enqueue_plant(p_plant, 'bank_drift_back', 'bank_drift_back:' || p_plant || ':' || s.drift_since,
              jsonb_build_object('since', s.drift_since, 'at', s.drift_clear_at,
                'banks', (select jsonb_agg(jsonb_build_object('name', coalesce(nullif(m.alias, ''), 'Inverter ' || r.sn),
                                                              'chargePct', round(r.batt_soc)::int) order by m.ord nulls last, r.sn)
                            from public.readings r left join plants.meta_info m on m.sn = r.sn
                           where r.plant_id = p_plant and r.ts = p_ts and r.batt_soc between 1 and 100)),
              'bank_drift:' || p_plant || ':' || s.drift_since || ':1');
            s.drift := false; s.drift_clear_at := null;
          end if;
        elsif s.drift then
          s.drift_clear_at := null;
        end if;
      end if;
    end if;
  elsif s.drift or s.drift_run_start is not null then
    s.drift := false; s.drift_run_start := null; s.drift_clear_at := null;
  end if;

  s.stepped_ts := p_ts;
  update private.plant_alert_state set
    grid_on = s.grid_on, grid_since = s.grid_since, grid_off_key = s.grid_off_key,
    grid_run_on = s.grid_run_on, grid_run_n = s.grid_run_n, grid_run_start = s.grid_run_start,
    last_dev = s.last_dev, new_ts = s.new_ts, stale = s.stale, stale_key = s.stale_key, stale_clear_at = s.stale_clear_at,
    hot = s.hot, hot_since = s.hot_since, hot_temp = s.hot_temp, hot_at = s.hot_at, hot_sent_at = s.hot_sent_at, hot_n = s.hot_n,
    hot_run_n = s.hot_run_n, hot_clear_at = s.hot_clear_at,
    drift = s.drift, drift_run_start = s.drift_run_start, drift_since = s.drift_since, drift_banks = s.drift_banks,
    drift_sent_at = s.drift_sent_at, drift_n = s.drift_n, drift_clear_at = s.drift_clear_at, stepped_ts = s.stepped_ts
  where plant_id = p_plant;
end $function$;
;

CREATE OR REPLACE FUNCTION public.api_export(p_from date, p_to date, p_plant bigint DEFAULT NULL::bigint)
 RETURNS text
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
declare
  pid bigint := public.my_plant(p_plant);
  tz  text;
  lo  bigint;
  hi  bigint;
  body text;
begin
  if pid is null then
    raise exception 'no plant' using errcode = '42501';
  end if;
  if p_from is null or p_to is null or p_to < p_from then
    raise exception 'bad range' using errcode = '22023';
  end if;
  if p_to - p_from > 365 then
    raise exception 'range too long' using errcode = '22023';
  end if;

  tz := public.plant_tz(pid);
  lo := public.day_start_epoch_tz(p_from, tz);
  hi := public.day_start_epoch_tz(p_to + 1, tz);

  -- SOLAR-808: one row per 5-minute block, read as every figure reads them (plants.block_rows, the
  -- plant's grid from plants.plant_5m), so the kWh columns add up to the app's figures. Watts: the
  -- block's average while read (each inverter over the seconds it covered, the inverters added).
  with r as (
    select b.ts, b.sn, b.covered_s, b.pv_wh::numeric as pv_wh, b.load_wh::numeric as load_wh,
           b.chg_wh::numeric as chg_wh, b.dis_wh::numeric as dis_wh
      from plants.block_rows(pid, lo, hi) b where b.covered_s > 0
  ),
  i as (
    select r.ts, sum(r.pv_wh) as pv, sum(r.load_wh) as home, sum(r.chg_wh) as chg, sum(r.dis_wh) as dis,
           sum(r.pv_wh * 3600.0 / r.covered_s) as pv_w, sum(r.load_wh * 3600.0 / r.covered_s) as home_w,
           sum(r.chg_wh * 3600.0 / r.covered_s) as chg_w, sum(r.dis_wh * 3600.0 / r.covered_s) as dis_w,
           avg(k.soc_last) as soc
      from r join plants.inverter_5m k on k.plant_id = pid and k.ts = r.ts and k.sn = r.sn
     group by r.ts
  ),
  g as (
    select g.ts, g.bought_wh::numeric as grid, g.bought_wh::numeric * 3600 / g.covered_s as grid_w
      from plants.plant_5m g where g.plant_id = pid and g.ts >= lo and g.ts < hi and g.covered_s > 0
  ),
  j as (
    select coalesce(i.ts, g.ts) as ts, i.pv, i.home, g.grid, i.chg, i.dis,
           i.pv_w, i.home_w, g.grid_w, i.chg_w, i.dis_w, i.soc
      from i full join g on g.ts = i.ts
  ),
  -- each row's kWh is the step in the running total, rounded: any run of rows adds up to its own
  -- total within 0.0001 kWh, however long (rounding each row alone drifts over a year)
  c as (
    select j.*, round(sum(coalesce(j.pv, 0)) over w / 1000, 4) as c_pv, round(sum(coalesce(j.home, 0)) over w / 1000, 4) as c_home,
           round(sum(coalesce(j.grid, 0)) over w / 1000, 4) as c_grid, round(sum(coalesce(j.chg, 0)) over w / 1000, 4) as c_chg,
           round(sum(coalesce(j.dis, 0)) over w / 1000, 4) as c_dis
      from j window w as (order by j.ts)
  ),
  x as (
    select c.*, c.c_pv - coalesce(lag(c.c_pv) over w, 0) as k_pv, c.c_home - coalesce(lag(c.c_home) over w, 0) as k_home,
           c.c_grid - coalesce(lag(c.c_grid) over w, 0) as k_grid, c.c_chg - coalesce(lag(c.c_chg) over w, 0) as k_chg,
           c.c_dis - coalesce(lag(c.c_dis) over w, 0) as k_dis
      from c window w as (order by c.ts)
  )
  select string_agg(
           -- not concat_ws: it drops a null and shifts the columns left
           to_char(public.local_ts_tz(x.ts, tz), 'YYYY-MM-DD HH24:MI')
             || ',' || coalesce(round(x.pv_w::numeric)::text, '')   || ',' || case when x.pv is not null then x.k_pv::text else '' end
             || ',' || coalesce(round(x.home_w::numeric)::text, '') || ',' || case when x.home is not null then x.k_home::text else '' end
             || ',' || coalesce(round(x.grid_w::numeric)::text, '') || ',' || case when x.grid is not null then x.k_grid::text else '' end
             || ',' || coalesce(round(x.chg_w::numeric)::text, '')  || ',' || case when x.chg is not null then x.k_chg::text else '' end
             || ',' || coalesce(round(x.dis_w::numeric)::text, '')  || ',' || case when x.dis is not null then x.k_dis::text else '' end
             || ',' || coalesce(round(x.soc::numeric)::text, ''),
           e'\n' order by x.ts)
    into body
    from x;

  return 'Time,Solar (W),Solar (kWh),Home (W),Home (kWh),From grid (W),From grid (kWh),'
         || 'Battery charging (W),Battery charging (kWh),Battery discharging (W),Battery discharging (kWh),Battery (%)'
         || e'\n' || coalesce(body || e'\n', '');
end $function$;
;

revoke all on function plants.batt_hot_c() from public, anon, authenticated;

update public.email_queue set data = data || jsonb_build_object('limitC', plants.batt_hot_c())
 where kind = 'batt_hot' and not data ? 'limitC';

commit;
