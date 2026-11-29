CREATE OR REPLACE FUNCTION msg.folded(q email_queue, p_channel text)
 RETURNS text
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- A6 (SOLAR-682): a "readings back" is not sent when a "reconnected", "shared plant back" or
  -- "brand back" went to the same person on the same channel in the 30 min before the readings
  -- returned (data.at), for the same gap. That other "back" already said it. 'wait' while such a
  -- "back" is still queued: both can clear in the same minute. null: send.
  select case when q.kind = 'logger_back' and q.user_id is not null then (
    select case when bool_or(o.status = 'sent' and o.done_at >= to_timestamp((q.data->>'at')::bigint) - interval '30 minutes')
                  then 'said by another back'
                when bool_or(o.status = 'queued') then 'wait' end
      from public.email_queue b join msg.outbox o on o.event_id = b.id and o.channel = p_channel
     where b.user_id = q.user_id and b.pair_key is not null
       and (b.kind in ('relinked', 'share_back') or b.data ? 'brand')
       -- the brand's "back" (data.brand) is one per person, for that brand's plants; a login's
       -- covers every plant on that login
       and (b.data->>'brand' = plants.brand_of(q.plant_id)
            or exists (select 1 from plants.user_plants pu where pu.user_id = q.user_id and pu.plant_id = q.plant_id
                          and pu.account_id::text = b.data->>'account'))
       and b.created_at >= to_timestamp((q.data->>'since')::bigint)) end
$function$;
