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
     -- newest day first, the queue's one lock order (SOLAR-815, history.check_queue)
     order by split_part(w, ':', 1)::date desc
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
