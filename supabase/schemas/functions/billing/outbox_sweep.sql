CREATE OR REPLACE FUNCTION billing.outbox_sweep(p_at timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare
  a record;
  st billing.status;
  s jsonb;
  n int := 0;
  kept timestamptz;
  d int;
  notice text;
  again bigint;
  free timestamptz;
begin
  if not billing.is_live() then return jsonb_build_object('live', false); end if;
  for a in select id from billing.accounts loop
    st := billing.account_status(a.id, p_at);
    if st.state = 'trialing' and st.trial_ends_at - p_at <= interval '2 days' then
      perform billing.outbox_put(a.id, 'trial_ends_soon', null, extract(epoch from st.trial_ends_at)::bigint::text,
        'trial_ends_soon:' || a.id || ':' || extract(epoch from st.trial_ends_at)::bigint, p_at, st.trial_ends_at, p_at);
    elsif st.state = 'ended' and st.access_ended_at is not null then
      if st.access_ended_at = st.trial_ends_at and p_at < st.trial_ends_at + interval '2 days'
         and not exists (select 1 from billing.subscriptions x where x.account = a.id) then
        perform billing.outbox_put(a.id, 'trial_ended', null, extract(epoch from st.trial_ends_at)::bigint::text,
          'trial_ended:' || a.id || ':' || extract(epoch from st.trial_ends_at)::bigint, p_at, p_at + interval '2 days', p_at);
      end if;
      -- the free plan's end (a grant ended last)
      if p_at < st.access_ended_at + interval '2 days'
         and exists (select 1 from billing.grants g where g.account = a.id and g.ends_at = st.access_ended_at) then
        perform billing.outbox_put(a.id, 'free_ended', null, extract(epoch from st.access_ended_at)::bigint::text,
          'free_ended:' || a.id || ':' || extract(epoch from st.access_ended_at)::bigint, p_at, p_at + interval '2 days', p_at);
      end if;
      foreach d in array array[14, 27] loop
        if p_at >= st.access_ended_at + make_interval(days => d) and p_at < st.access_ended_at + make_interval(days => d + 2) then
          s := billing.account_state(a.id, p_at);
          kept := (select min((p->>'delete_at')::timestamptz) from jsonb_array_elements(s->'plants') p
                    where (p->>'chosen')::boolean and (p->>'delete_at')::timestamptz > p_at);
          if kept is not null then
            perform billing.outbox_put(a.id, 'history_delete_soon', null, extract(epoch from kept)::bigint::text,
              'history_delete_soon:' || d || ':' || a.id || ':' || extract(epoch from st.access_ended_at)::bigint,
              p_at, kept, p_at);
          end if;
        end if;
      end loop;
    elsif st.state = 'past_due' then
      perform billing.payment_reminder_put(a.id, st, p_at);                                    -- 0276
    elsif st.state = 'active' and st.sub is null then
      -- the free plan's last 14 and last 2 days, unless a plan is booked after it. One given with less
      -- left than that gets only what still fits.
      free := billing.free_until(a.id, p_at);
      if free is not null and (billing.booked_sub(a.id, p_at)).id is null then
        foreach d in array array[14, 2] loop
          if p_at >= free - make_interval(days => d) and p_at < free - make_interval(days => d) + interval '2 days'
             and (select min(g.starts_at) from billing.grants g where g.account = a.id and g.ends_at = free) <= free - make_interval(days => d) then
            perform billing.outbox_put(a.id, 'free_ends_soon', null, extract(epoch from free)::bigint::text,
              'free_ends_soon:' || d || ':' || a.id || ':' || extract(epoch from free)::bigint, p_at, free, p_at);
          end if;
        end loop;
      end if;
    elsif st.state = 'active' and st.sub is not null and st.cancel_at is null then
      -- 60 days: terms.html promises it (SOLAR-755)
      if st.interval = 'year' and st.period_end - p_at <= interval '60 days' and st.period_end > p_at then
        notice := 'renewal_soon:' || st.sub || ':' || extract(epoch from st.period_end)::bigint;
        -- dropped unsent while the plan was not renewing (cancelled, unpaid), and it renews again:
        -- a row of its own
        select q.id into again from public.email_queue q join msg.outbox o on o.event_id = q.id and o.channel = 'email'
         where q.user_id = (select x.user_id from billing.accounts x where x.id = a.id)
           and (q.key = notice or starts_with(q.key, notice || ':'))
           and o.status = 'dropped' and o.drop_reason = 'not renewing'
           and o.batch_key is null                  -- never handed to the mail service
         order by q.id desc limit 1;
        perform billing.outbox_put(a.id, 'renewal_soon', null, st.sub::text,
          notice || coalesce(':' || again, ''), p_at, st.period_end, p_at);
      end if;
      if st.period_end - p_at <= interval '30 days' and (billing.money_state(a.id, p_at, st.state)->>'card_expires_first')::boolean then
        perform billing.outbox_put(a.id, 'card_expiring', null, (billing.active_method(a.id)).id::text,
          'card_expiring:' || (billing.active_method(a.id)).id || ':' || extract(epoch from st.period_end)::bigint,
          p_at, st.period_end, p_at);
      end if;
    end if;
  end loop;
  -- billing's emails wait in the one queue (SOLAR-682)
  select count(*) into n from msg.outbox o where o.channel = 'email' and o.status = 'queued'
     and o.kind in (select k.key from billing.outbox_kinds k);
  return jsonb_build_object('queued', n);
end $function$;
