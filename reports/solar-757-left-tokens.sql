-- SOLAR-757, read only: brand tokens in the vault that no login holds (left when a user was removed in the
-- Supabase dashboard before 0328). Counts only; the token itself is never read.
select count(*) as left_tokens, min(s.created_at)::date as oldest, max(s.created_at)::date as newest,
       count(*) filter (where exists (select 1 from plants.logins l where l.id::text = regexp_replace(s.name, '^(brand|sunsynk)_refresh_', ''))) as of_a_login_that_exists
  from vault.secrets s
 where s.name ~ '^(brand|sunsynk)_refresh_[0-9a-f-]{36}$'
   and not exists (select 1 from plants.logins l where l.refresh_secret_id = s.id);
