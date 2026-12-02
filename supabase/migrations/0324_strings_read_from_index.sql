-- ============================================================================
-- 0324 — the string check reads its 15 days from an index (SOLAR-739).
--
-- api_string_health timed out 4 times in the 24 h before 1 Dec 21:20 SAST (8 s limit), each time
-- the first call after a quiet spell. It did not wait on anything: it opened a table page for
-- nearly every minute of 15 days, about 12,500 pages (98 MB) not in memory for plant 495944
-- (4.2 s on 2 Dec, 0.15 s straight after). On some days it read every plant's rows by the ts key.
-- The function is unchanged. The (plant_id, ts) index now carries the three columns it sums, so a
-- finished day is read from the index alone, whatever other plants share its table pages.
--
-- The index can answer alone only for vacuumed pages. A day's table was vacuumed when 20% of it was new
-- or dead, so deleting one plant's rows (2 Dec: 2,880 of 30,000) left a finished day with none.
-- Each day's table now vacuums at 2%.
-- ============================================================================

begin;
set local lock_timeout = '5s';
lock table public.strings in access exclusive mode;

create index strings_plant_ts_cover_idx on public.strings (plant_id, ts) include (sn, no, power_w);
drop index public.strings_plant_ts_idx;

do $$
declare r record;
begin
  for r in select i.inhrelid::regclass as t from pg_inherits i where i.inhparent = 'public.strings'::regclass loop
    execute format('alter table %s set (autovacuum_vacuum_scale_factor = 0.02, autovacuum_vacuum_insert_scale_factor = 0.02)', r.t);
  end loop;
end $$;

CREATE OR REPLACE FUNCTION private.ensure_day_partition(p_parent text, p_day date)
 RETURNS boolean
 LANGUAGE plpgsql
 SET search_path TO 'pg_temp'
AS $function$
declare
  lo bigint := extract(epoch from p_day::timestamp at time zone 'UTC')::bigint;
  child text := format('%s_d%s', p_parent, to_char(p_day, 'YYYYMMDD'));
begin
  -- already covered, by a day partition or a monthly one not yet split
  if exists (
    select 1 from pg_inherits i join pg_class c on c.oid = i.inhrelid
     where i.inhparent = ('public.' || p_parent)::regclass
       and private.partbound_epoch(pg_get_expr(c.relpartbound, c.oid), 'FROM') <= lo
       and private.partbound_epoch(pg_get_expr(c.relpartbound, c.oid), 'TO')   >  lo) then
    return false;
  end if;
  execute format('create table public.%I partition of public.%I for values from (%s) to (%s)',
    child, p_parent, lo, lo + 86400);
  execute format('alter table public.%I enable row level security', child);
  execute format('revoke all on public.%I from anon, authenticated', child);
  -- vacuumed early, so the string check reads it from its index alone (SOLAR-739)
  if p_parent = 'strings' then
    execute format('alter table public.%I set (autovacuum_vacuum_scale_factor = 0.02, autovacuum_vacuum_insert_scale_factor = 0.02)', child);
  end if;
  return true;
end $function$;

commit;
