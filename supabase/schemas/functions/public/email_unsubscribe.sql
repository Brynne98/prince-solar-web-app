CREATE OR REPLACE FUNCTION public.email_unsubscribe(p_token uuid, p_kind text)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  -- SOLAR-731: the brand switch was 'sunsynk'; links in emails sent before keep working
  if p_kind = 'sunsynk' then p_kind := 'brand'; end if; -- reuse-check: allow
  if p_kind not in ('weekly','monthly','yearly','grid','battery','panels','readings','brand','reminders') then
    return false;
  end if;
  update public.email_prefs set
    weekly    = weekly    and p_kind <> 'weekly',
    monthly   = monthly   and p_kind <> 'monthly',
    yearly    = yearly    and p_kind <> 'yearly',
    grid      = grid      and p_kind <> 'grid',
    battery   = battery   and p_kind <> 'battery',
    panels    = panels    and p_kind <> 'panels',
    readings  = readings  and p_kind <> 'readings',
    brand     = brand     and p_kind <> 'brand',
    reminders = reminders and p_kind <> 'reminders'
  where unsub_token = p_token;
  return found;
end $function$;
