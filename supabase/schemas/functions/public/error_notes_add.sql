CREATE OR REPLACE FUNCTION public.error_notes_add(p_notes jsonb)
 RETURNS void
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- every error the functions noted, counted before PostHog's hourly cap (SOLAR-682 E5)
  -- ref: the caller's own id for the note (PostHog's event id): a retried call counts once
  -- old_app: from a cached older copy of the web app (SOLAR-711): never mailed on its own
  -- blip: a network blip (SOLAR-711): mailed only when it repeats; in_run: a background run's
  insert into private.error_notes (fn, kind, n, crashed, old_app, blip, in_run, sample, ref)
  select left(coalesce(e->>'fn', '?'), 60), left(coalesce(e->>'kind', '?'), 200), greatest(coalesce((e->>'n')::int, 1), 1),
         coalesce((e->>'crashed')::boolean, false) and not coalesce((e->>'old_app')::boolean, false)
           and not coalesce((e->>'blip')::boolean, false),
         coalesce((e->>'old_app')::boolean, false), coalesce((e->>'blip')::boolean, false),
         coalesce((e->>'blip')::boolean, false) and coalesce((e->>'in_run')::boolean, false),
         left(e->>'sample', 300), left(e->>'ref', 100)
    from jsonb_array_elements(coalesce(p_notes, '[]')) e
  on conflict do nothing
$function$;
