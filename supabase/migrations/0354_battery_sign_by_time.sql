-- SOLAR-786: the battery sign check compares rows by time, not by row count. It took the row 30
-- real rows back and wanted it 28-35 min earlier; an inverter that uploads every 5 minutes has a
-- real row every ~5 min, so that row was ~150 min back and the check never voted. Now the earlier
-- row is the newest real row 28-35 min back (a RANGE window), the sign must not change from that
-- row on, and the span needs 6 real rows with no gap over 10 min. A decision that turns the sign also turns the 5-minute
-- rows with no raw rows left in their slot (readings_5m, and agg_5m slots known to hold no brand
-- refill minutes); days still raw are redone as before. agg_minute_rollup does not take the
-- rollup key, so a flip in the same moment as its 04:40 run can still leave a slot behind (as
-- before this change). The check runs only for plants with no sign yet (private.plant_checks), so plants
-- already decided are not touched. Going back: batt_sign_detect in 0266.

begin;
set local lock_timeout = '5s';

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
