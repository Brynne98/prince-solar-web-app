CREATE OR REPLACE FUNCTION billing.card_page_end(p_att billing.payment_attempts, p_inv billing.invoices)
 RETURNS timestamp with time zone
 LANGUAGE sql
 STABLE
 SET search_path TO 'billing', 'pg_temp'
AS $function$
  -- when a card page with no final answer is failed, so nothing waits on it for ever: a renewal's,
  -- opened before its plan's cutoff, a day after the cutoff (0248); a money-back page a day after
  -- the cutoff, or a day after it opened when that was later or no plan runs. Other pages: never.
  select case p_inv.kind
    when 'renewal' then case when p_att.created_at < c then c + interval '24 hours' end
    when 'owed' then greatest(p_att.created_at, coalesce(c, p_att.created_at)) + interval '24 hours'
  end
    from (select billing.sub_cutoff(p_inv.subscription) c) x
$function$;
