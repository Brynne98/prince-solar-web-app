CREATE OR REPLACE FUNCTION public.error_notes_add(p_notes jsonb)
 RETURNS void
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- every error the functions noted, counted before PostHog's hourly cap (SOLAR-682 E5)
  -- ref: the caller's own id for the note (PostHog's event id): a retried call counts once
  insert into private.error_notes (fn, kind, n, crashed, sample, ref)
  select left(coalesce(e->>'fn', '?'), 60), left(coalesce(e->>'kind', '?'), 200), greatest(coalesce((e->>'n')::int, 1), 1),
         coalesce((e->>'crashed')::boolean, false), left(e->>'sample', 300), left(e->>'ref', 100)
    from jsonb_array_elements(coalesce(p_notes, '[]')) e
  on conflict do nothing
$function$;
