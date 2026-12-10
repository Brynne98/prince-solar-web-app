-- SOLAR-749: a deleted account's id was left in two tables with no link to auth.users:
-- public.config_changes.changed_by (a plant another account keeps keeps its change log) and
-- private.test_users. Now the id goes with the person: the log row stays without it, the tester row goes.
-- Ids of people already deleted are cleared first, or the new links would not hold.
begin;

update public.config_changes c set changed_by = null
 where changed_by is not null and not exists (select 1 from auth.users u where u.id = c.changed_by);
alter table public.config_changes
  add constraint config_changes_changed_by_fkey foreign key (changed_by) references auth.users (id) on delete set null;

delete from private.test_users t where not exists (select 1 from auth.users u where u.id = t.user_id);
alter table private.test_users
  add constraint test_users_user_id_fkey foreign key (user_id) references auth.users (id) on delete cascade;

commit;
