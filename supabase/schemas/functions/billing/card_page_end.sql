CREATE OR REPLACE FUNCTION billing.card_page_end(p_att billing.payment_attempts, p_inv billing.invoices)
 RETURNS timestamp with time zone
 LANGUAGE sql
 STABLE
 SET search_path TO 'billing', 'pg_temp'
AS $function$
  -- when a card page with no final answer is failed, so nothing waits on it for ever: a renewal's
  -- a day after its plan's cutoff (0248), or after it opened if later (none while the plan has no
  -- cutoff); a money-back page the same, or a day after it opened when no plan runs. Others: never.
  select case p_inv.kind
    when 'renewal' then case when c is not null then greatest(p_att.created_at, c) + interval '24 hours' end
    when 'owed' then greatest(p_att.created_at, coalesce(c, p_att.created_at)) + interval '24 hours'
  end
    from (select billing.sub_cutoff(p_inv.subscription) c) x
$function$;
