CREATE OR REPLACE FUNCTION public.temps_due(p_ts bigint, p_at timestamp with time zone DEFAULT now())
 RETURNS TABLE(account_id uuid, user_id uuid, username text, brand text, access_token text, access_expires_at bigint, plant_id bigint, plant_name text, timezone text, plant_version bigint, sn text, ord integer)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
#variable_conflict use_column
declare
  -- a variable, not now() in the query, so partition pruning opens at most 2 daily partitions
  v_floor bigint := least(extract(epoch from p_at)::bigint, p_ts) - 86400;
  v_bucket int := (((p_ts / 60) % 30) + 30) % 30;
begin
  return query
  with pick as (
    select distinct on (r.plant) r.plant, r.lane
      from billing.reading_routes(p_at) r
     order by r.plant, r.via_share, r.since, r.lane
  ),
  due as (
    select sa.id as account_id,
           sa.user_id,
           sa.username,
           bp.brand,
           tk.access_token,
           tk.access_expires_at,
           p.plant as plant_id,
           (select lp.plant_name from plants.list_info lp
             where lp.plant = p.plant and lp.plant_name is not null
             order by lp.last_seen_at desc nulls last limit 1) as plant_name,
           bp.time_zone as timezone,
           bp.version as plant_version,
           i.sn,
           coalesce(m.ord, 9999) as ord
      from pick p
      join plants.login_info sa on sa.id = p.lane
      join plants.login_tokens tk on tk.id = sa.id
      join plants.plant_info bp on bp.id = p.plant
      join private.inverters i
        on i.plant_id = p.plant
       and (i.account_id = sa.id
            or i.plant_id in (select lp.plant from plants.list_info lp where lp.login = sa.id))
      left join private.meta m on m.sn = i.sn
      left join lateral (
        select r.ts, r.carried
          from public.readings r
         where r.sn = i.sn and r.ts > v_floor
         order by r.ts desc
         limit 1
      ) lr on true
     -- JS [...sn] iterates code points, then charCodeAt(0) takes only the high
     -- surrogate for supplementary characters. PostgreSQL ascii returns the whole point.
     where coalesce((select sum(case when cp < 65536 then cp else 55296 + (cp - 65536) / 1024 end)
                       from (select ascii(ch) as cp from regexp_split_to_table(i.sn, '') ch) chars), 0) % 30 = v_bucket
       and lr.ts >= p_ts - 120
       and lr.carried is false
  ),
  dedup as (
    select distinct on (d.sn) d.*
      from due d
     order by d.sn, d.account_id, d.ord, d.plant_id
  )
  select d.account_id, d.user_id, d.username, d.brand, d.access_token, d.access_expires_at,
         d.plant_id, d.plant_name, d.timezone, d.plant_version, d.sn, d.ord
    from dedup d
   order by d.account_id, d.ord, d.sn;
end $function$;
