CREATE OR REPLACE FUNCTION private.checks_due(p_at timestamp with time zone)
 RETURNS TABLE(name text, since timestamp with time zone, due_at timestamp with time zone, sample text)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- The failing checks whose failure admin@ has not been mailed. A failure is mailed once, however
  -- long it lasts. One that cleared and failed again is due an hour after its last email, if it still
  -- fails then, so a flapping check is at most one email an hour. error-mail is the email path's own
  -- check: the heartbeat says it, an email could not. 'first' (billing: account ids and payment
  -- references) stays out of the email; count says how many.
  select c.name, c.since, greatest(c.since, m.mailed_at + interval '1 hour'),
         left((select string_agg(d.key || ': ' || regexp_replace(d.value, '[^\s"''<>@]+@[^\s"''<>@]+\.[a-z]{2,}', '[email]', 'gi'), ', ')
                 from jsonb_each_text(case when jsonb_typeof(c.detail) = 'object' then c.detail - 'first' end) d), 300)
    from private.job_checks c
    left join private.error_mailed m on m.fn = 'check' and m.kind = c.name
   where c.failing and c.name <> 'error-mail'
     and (m.mailed_at is null or (m.mailed_at < c.since and m.mailed_at <= p_at - interval '1 hour'))
$function$;
