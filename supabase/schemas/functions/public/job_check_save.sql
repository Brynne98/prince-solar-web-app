CREATE OR REPLACE FUNCTION public.job_check_save(p_changes jsonb)
 RETURNS void
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
  insert into private.job_checks as t (name, failing, since, detail)
  select x.name, x.failing, now(), x.detail
    from jsonb_to_recordset(coalesce(p_changes, '[]')) as x(name text, failing boolean, detail jsonb)
   where x.name is not null and x.failing is not null
  on conflict (name) do update set failing = excluded.failing, since = excluded.since, detail = excluded.detail
  -- two runs at once both see the flip: the second must not make it a new failure (SOLAR-758)
  where t.failing is distinct from excluded.failing;
  -- a listed item's own check (billing:refund_failed#..., SOLAR-759) goes a month after it cleared
  with gone as (
    delete from private.job_checks where name like '%#%' and not failing and since < now() - interval '30 days' returning name)
  delete from private.error_mailed m using gone where m.fn = 'check' and m.kind = gone.name;
$function$;
