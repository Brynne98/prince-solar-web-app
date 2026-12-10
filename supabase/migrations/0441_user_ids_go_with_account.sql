-- SOLAR-749: a deleted account's id was left behind in three places:
-- public.config_changes.changed_by (a plant another account keeps keeps its change log),
-- private.test_users, and the quiet plants in the staff page's snapshots (8 days).
-- Now the id goes with the person: the log row stays without it, the tester row goes, and
-- public.api_account_delete takes the person out of the snapshots.
-- The links go on unchecked first, in a short transaction, so an account deleted while this runs is
-- handled by them; then the ids of people already deleted are cleared and the links checked, which
-- blocks no sign-in or delete. Going back: drop the two constraints and the index; api_account_delete as 0283.
begin;
set local lock_timeout = '5s';
alter table public.config_changes
  add constraint config_changes_changed_by_fkey foreign key (changed_by) references auth.users (id) on delete set null not valid;
alter table private.test_users
  add constraint test_users_user_id_fkey foreign key (user_id) references auth.users (id) on delete cascade not valid;

CREATE OR REPLACE FUNCTION public.api_account_delete()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'private', 'vault', 'pg_temp'
AS $function$
declare
  uid uuid := auth.uid();
  acc record;
  gone jsonb;
  orphans bigint[];
begin
  -- 0247's lock order, kept: the billing-run lock, then the lock of each login its links hang on
  -- (its own and the share login), then the link rows, then the account (billing.delete_account).
  -- A reconnect, a claim of a lapsed share and the poller's share update take them in this order;
  -- the other way round deadlocks (scripts/billing-lock-test.mjs)
  perform pg_advisory_xact_lock_shared(3, 0);
  if uid is null then raise exception 'not signed in' using errcode = '42501'; end if;
  for acc in select x.id from (select id from plants.login_info where user_id = uid
                               union select account_id from plants.user_plants where user_id = uid and account_id is not null) x
              order by x.id loop
    perform pg_advisory_xact_lock(1, hashtext(acc.id::text));
  end loop;
  perform 1 from plants.list_info lp join plants.login_info l on l.id = lp.login
   where l.user_id = uid order by lp.login, lp.plant for update of lp;
  -- the logins' secrets first: billing.delete_account's cascade takes the login rows with it
  perform plants.user_secrets_clear(uid);
  gone := case when exists (select 1 from billing.accounts where user_id = uid)
               then billing.delete_account((select id from billing.accounts where user_id = uid))
               else jsonb_build_object('unprotected', '[]'::jsonb) end;
  orphans := array(select (x)::bigint from jsonb_array_elements_text(gone->'unprotected') x);
  perform plants.user_logins_delete(uid);   -- its lists and events go with it; claims went with the account
  insert into public.email_queue (to_email, kind, key, priority)
  select email, 'account_deleted', 'account_deleted:' || uid, 1 from auth.users where id = uid and email is not null
  on conflict do nothing;
  -- the staff page's snapshots list quiet plants by person, for 8 days (SOLAR-749)
  update private.admin_snapshot s
     set data = jsonb_set(s.data, '{quiet,rows}', (select coalesce(jsonb_agg(r), '[]') from jsonb_array_elements(s.data->'quiet'->'rows') r
                                                     where r->>'user' is distinct from uid::text))
   where s.data->'quiet'->'rows' @> jsonb_build_array(jsonb_build_object('user', uid));
  delete from public.profiles where user_id = uid;
  delete from auth.users where id = uid;
  return jsonb_build_object('deleted', true, 'plantsRemoved', coalesce(cardinality(orphans), 0));
end $function$;

commit;

-- an account's delete finds its changes without reading the whole log
create index concurrently if not exists config_changes_changed_by on public.config_changes (changed_by) where changed_by is not null;

update public.config_changes c set changed_by = null
 where changed_by is not null and not exists (select 1 from auth.users u where u.id = c.changed_by);
delete from private.test_users t where not exists (select 1 from auth.users u where u.id = t.user_id);
alter table public.config_changes validate constraint config_changes_changed_by_fkey;
alter table private.test_users validate constraint test_users_user_id_fkey;
