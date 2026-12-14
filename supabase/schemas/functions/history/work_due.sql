CREATE OR REPLACE FUNCTION history.work_due(p_at timestamp with time zone DEFAULT now())
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- SOLAR-1008: whether History has any work due by the side-job cutoff at :40 (or an open import
  -- that history.tidy may need to close). Uses days_due, totals_pkey, and imports_one_open indexes.
  select exists (
    select 1 from history.days d
     where d.status = 'queued'
       and d.due_at <= date_trunc('minute', p_at) + interval '40 seconds'
       and (d.claimed_until is null or d.claimed_until <= date_trunc('minute', p_at) + interval '40 seconds')
  )
  or exists (
    select 1 from history.totals t
     where t.due_at <= date_trunc('minute', p_at) + interval '40 seconds'
       and (t.claimed_until is null or t.claimed_until <= date_trunc('minute', p_at) + interval '40 seconds')
  )
  or exists (
    select 1 from history.imports i
     where i.status = 'open'
  );
$function$;
