-- SOLAR-957: low battery works on its own. Its level per plant (plants.settings.battery_alert_pct,
-- null: off) is its on/off; the Battery switch (email and pop-up) covers only too hot and uneven
-- charging. battery_low leaves email_switch, so email_guard asks no switch for it and push_guard's
-- push_wanted(null) is true; both guards ask the level instead, so Off stops one already queued.
-- It still lists with Battery under the bell (alert_group).

CREATE OR REPLACE FUNCTION private.email_switch(p_kind text)
 RETURNS text
 LANGUAGE sql
 IMMUTABLE
AS $function$
  select case
    when p_kind in ('grid_down', 'grid_back') then 'grid'
    -- battery_low has no switch: its level per plant is its on/off (SOLAR-957)
    when p_kind in ('batt_hot', 'batt_hot_back', 'bank_drift', 'bank_drift_back') then 'battery'
    when p_kind in ('string_dead', 'string_back') then 'panels'
    when p_kind in ('logger_stale', 'logger_back') then 'readings'
    when p_kind in ('brand_down', 'brand_back') then 'brand'
    when p_kind = 'report_week' then 'weekly'
    when p_kind = 'report_month' then 'monthly'
    when p_kind = 'report_year' then 'yearly'
    when p_kind in ('unpaid_reminder', 'unpaid_last', 'unpaid_deleted', 'free_week_soon', 'winback') then 'reminders'
  end
$function$;

CREATE OR REPLACE FUNCTION private.alert_group(p_kind text)
 RETURNS text
 LANGUAGE sql
 IMMUTABLE
AS $function$
  -- battery_low lists with Battery under the bell, though no switch silences it (SOLAR-957)
  select coalesce(private.email_switch(p_kind), case when p_kind in ('needs_relink', 'relinked', 'share_down', 'share_back') then 'brand'
                                                    when p_kind = 'battery_low' then 'battery' end)
$function$;

CREATE OR REPLACE FUNCTION msg.email_guard(p_o msg.outbox)
 RETURNS text
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select case
           when p_o.expires_at <= now() then 'too old'
           when q.id is null then 'event gone'
           -- billing's own holds and send-time check (SOLAR-682): 'wait' holds the row
           when b.why is not null then b.why
           when msg.folded(q, 'email') is not null then msg.folded(q, 'email')
           -- A6: the reason may have turned since it was queued (plants.now)
           when q.kind = 'logger_stale' and private.readings_said_elsewhere(q.plant_id) then 'said by another message'
           -- kept in the app's bell, no email (notify build, SOLAR-415)
           when q.kind in ('batt_hot_back', 'bank_drift_back') then 'no email for this kind'
           -- low battery has no switch: its level is its on/off, asked again when sent (SOLAR-957)
           when q.kind = 'battery_low' and q.plant_id is not null
                and (select c.battery_alert_pct from plants.settings c where c.plant_id = q.plant_id) is null then 'switched off'
           when q.user_id is not null and private.email_switch_of(q.kind, q.data) is not null
                and not public.email_wanted(q.user_id, private.email_switch_of(q.kind, q.data)) then 'switched off'
           when q.plant_id is not null and q.user_id is not null and q.kind not in ('needs_relink', 'share_removed', 'plant_off_login')
                and not exists (select 1 from plants.user_plants pu where pu.user_id = q.user_id and pu.plant_id = q.plant_id)
             then 'plant removed'
           -- plan, chosen plant, still reached: asked again when sent (email_claim 0247)
           when q.kind like 'report\_%' and q.user_id is not null
                and not billing.report_wanted((select ba.id from billing.accounts ba where ba.user_id = q.user_id), q.plant_id)
             then 'report not wanted'
           -- reconnect: the login may hold other chosen plants; email_claim never asked (review).
           -- share_removed / plant_off_login: the plant has just left the account.
           when q.plant_id is not null and q.user_id is not null and not msg.email_any_plant(q.kind) and not exists (
                  select 1 from billing.seats se join billing.accounts ba on ba.id = se.account
                   where ba.user_id = q.user_id and se.plant = q.plant_id and se.closed_at is null)
             then 'plant not chosen'
           -- needs_relink is queued just before the login is marked broken (0261)
           when q.plant_id is not null and q.user_id is not null and not msg.email_any_plant(q.kind)
                and not private.plant_live(q.user_id, q.plant_id) then 'plant not live'
           when q.kind = 'welcome' and exists (select 1 from plants.user_plants pu where pu.user_id = q.user_id)
             then 'plant linked'
           when q.kind = 'need_a_hand' and exists (select 1 from plants.login_info a where a.user_id = q.user_id)
                and not private.pick_waiting(q.user_id)
             then 'login added'
           when q.kind = 'add_plant_reminder'
                and (exists (select 1 from plants.login_info a where a.user_id = q.user_id)
                     or exists (select 1 from plants.user_plants pu where pu.user_id = q.user_id))
             then 'login or plant added'
           when coalesce(q.to_email, (select u.email::text from auth.users u where u.id = q.user_id), p_o.to_email) is null
             then 'no address'
           -- bounced for good, marked as spam or on the sender's block list (0281, SOLAR-679 F13)
           when private.mail_blocked(coalesce(q.to_email, (select u.email::text from auth.users u where u.id = q.user_id), p_o.to_email))
             then 'address blocked'
           when q.pair_key is not null then
             case msg.email_down_state(q.user_id, q.pair_key)
               when 'wait' then 'wait' when 'dropped' then 'down not sent' end
         end
    from (select 1) one
    left join public.email_queue q on q.id = p_o.event_id
    left join lateral (select billing.mail_check(q, now()) why
                        where exists (select 1 from billing.outbox_kinds k where k.key = q.kind)) b on true
$function$;;

CREATE OR REPLACE FUNCTION msg.push_guard(p_o msg.outbox)
 RETURNS text
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select case
           when p_o.expires_at <= now() then 'too old'
           when q.id is null then 'event gone'
           when msg.folded(q, 'push') is not null then msg.folded(q, 'push')
           -- A6: the reason may have turned since it was queued (plants.now)
           when q.kind = 'logger_stale' and private.readings_said_elsewhere(q.plant_id) then 'said by another message'
           when q.plant_id is not null
                and not exists (select 1 from plants.user_plants pu where pu.user_id = q.user_id and pu.plant_id = q.plant_id)
             then 'plant removed'
           when q.plant_id is not null and not exists (
                  select 1 from billing.seats se join billing.accounts ba on ba.id = se.account
                   where ba.user_id = q.user_id and se.plant = q.plant_id and se.closed_at is null)
             then 'plant not chosen'
           -- needs_relink is queued just before the login is marked broken (trigger order on
           -- sunsynk_accounts), so its plant is never read at send time: no live test for the login kinds
           when q.plant_id is not null and q.kind not in ('needs_relink', 'relinked')
                and not private.plant_live(q.user_id, q.plant_id) then 'plant not live'
           -- low battery has no switch: its level is its on/off, asked again when sent (SOLAR-957)
           when q.kind = 'battery_low' and q.plant_id is not null
                and (select c.battery_alert_pct from plants.settings c where c.plant_id = q.plant_id) is null then 'switched off'
           when not private.push_wanted(q.user_id, private.email_switch(q.kind)) then 'switched off'
           when q.pair_key is not null then
             case msg.push_down_state(q.user_id, q.pair_key)
               when 'wait' then 'wait' when 'dropped' then 'down had no pop-up' end
         end
    from (select 1) one
    left join public.email_queue q on q.id = p_o.event_id
$function$;;
