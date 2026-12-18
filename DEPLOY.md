# Deploying

Production ships only through `npm run release` (`scripts/release.mjs`, SOLAR-679 F2, F3), run
from Brynne's Mac on his say-so. Decided 2026-11-26: he is the only developer, so no production
key lives in GitHub; GitHub runs the tests only. Revisit when more developers join. The script
takes one commit through five stages and stops at the first failure:

1. **Checks**: on `main`, clean tree, HEAD equals `origin/main`, and every GitHub check for that
   commit green (node, deno, sql, staging).
2. **Database**: the `functions_url` Vault secret if missing; every live function compared with
   its file, except those the pending migrations change. When 0460 is pending, the release
   installs the backward-compatible billing handler first so the new cron route exists
   when the migration registers it. A failed install stops the release before `supabase db push`.
3. **Functions**: `supabase functions deploy` (unchanged ones are skipped), then every live
   database function compared with its file (`node scripts/db-files.mjs --live`).
4. **Frontend**: built from a clean copy of the commit with content-named files and source
   maps; the maps go to PostHog and are deleted; `wrangler pages deploy`; then the live
   `config.js` must show the version and every `/build/*.js.map` must answer 404 (F19).
5. **IndexNow** (SOLAR-860): the sitemap's URLs are POSTed to `api.indexnow.org` (`scripts/indexnow.mjs`;
   the key is public, in `public/<key>.txt`). One log line; a failure warns and never stops the release.

For an approved standalone database change, first run
`supabase db push --remote=<ref> --skip-vault --dry-run` and verify the single expected file.
Then run `npm run release -- --database-only <migration.sql>` using its exact filename.
The normal branch, GitHub, Vault presence and schema checks apply. This mode stops if
the pending list differs or the billing handler must ship first. It skips Vault writes,
Edge Functions, Pages and IndexNow, then verifies the functions and migration ledger.

Backend before frontend: new UI must never call an RPC that isn't there yet. Migrations and
functions stay backward-compatible with the frontend still live.

> The deploy thread ships and verifies. It does not write feature code. Broken builds,
> leftover debug code, uncommitted work or migration drift get reported, not fixed.
> The only files it edits are `public/config.js` and `supabase/functions/_shared/errors.ts`, to bump the version.

---

## Before a release

**Version.** Ask which number to use (semver). Set it in `public/config.js`
(`window.APP_VERSION`) and in `supabase/functions/_shared/errors.ts` (`APP_VERSION`); `npm test`
fails while they differ. Commit, push to main, wait for the checks.

**Backup** (rule since 29 Nov, SOLAR-705). Supabase's automatic daily backup is the base: Pro keeps
7 days (`supabase backups list --remote=<ref>` shows them; PITR is off). A dump to this Mac is taken
only when a migration deletes or rewrites existing rows, or drops a table or column. Then dump only
the tables that migration touches, plus the ones that can't be refilled: `billing.*`, `auth.users`,
`public.plant_config`, `plants.plants`, `plants.logins`, `plants.login_plants`. Never the reading
tables (readings, strings, agg_*, inverter_history, plant_energy): they refill from the brand or sit
in the daily backup. Outside the repo (it is public):
First the names to leave out, `<x>` (`-x` on readings or strings alone still dumps every one of their partitions):
`select string_agg(t, ',') from (select format('%s.%s', n.nspname, c.relname) t from pg_class c join pg_namespace n on n.oid = c.relnamespace where c.relkind in ('r','p') and n.nspname = 'public' and (c.relname ~ '^(readings|strings)(_|$)' or c.relname in ('agg_minute','agg_5m','readings_5m','strings_5m','inverter_history','inverter_history_5m','plant_energy'))) s`
`supabase db dump --remote=<ref> --data-only -s <schemas of those tables> -x <x> -f ~/Backups/prince-solar/<date>-pre-<nnnn>/data.sql`
(the CLI picks schemas with `-s` and leaves tables out with `-x`; it has no flag to pick one table).
A migration that only creates tables, adds columns or replaces functions needs no dump.
`npm run release` takes no backup itself.

## Running it

```bash
npm run release
```

`npm run release -- --frontend-only` ships the front end alone: the checks, no migration (it stops
if one is pending), no function deploy, then stage 4. The version bump still changes
`_shared/errors.ts`, so the live functions keep reporting the old version until the next full release.

Logins it uses, all on this Mac, none in a file:

- Supabase CLI: its stored login (keychain).
- Cloudflare: `npx wrangler@4.20.0 login`, once.
- PostHog source maps: a personal API key in the keychain,
  `security add-generic-password -s prince-solar-posthog-cli -a admin -w`. Missing: the maps are
  not uploaded (a warning), and still never published.

**Cloudflare does not build on push** (F2): in the Pages project, automatic production
deployments are off, so a push never publishes the site; only the release uploads.
`.github/workflows/secrets-guard.yml` still scans every push to main for secrets.

## After it

```bash
curl -s -X POST https://pmakzojwhouamawgszrc.supabase.co/rest/v1/rpc/api_health \
  -H "apikey: sb_publishable_PTYy9-EiqSFUVaFMLlCMnQ_DejfmixB" \
  -H 'Content-Type: application/json' -d '{}'
# expect {"stale": false}: the logger survived
```

## Paging

One problem, one email (SOLAR-711). A failing check is an email from `error-alert` that names it, sent
once per failure and at most once an hour for one that clears and fails again; no email when it
recovers (SOLAR-758, 0331). Better Stack (free plan, email to admin@) is the dead-man signal
(SOLAR-679 F12). PostHog sends no job alarms; server errors are error-alert's own email (below).

| Monitor | Kind | Period, grace | Sent by |
|---|---|---|---|
| job_check | heartbeat | 5 min, 3 min | `job-check` every run; `/fail` while a check's email has waited 15 minutes unsent (`error-mail`), or when the email service refused one for good. No beat: job-check, pg_cron, pg_net or the database stopped |
| app | uptime | 3 min | Better Stack loads https://app.princesolarhub.co.za: the site, not the backend |

A check fails on work pending past its limit (a reader group silent 5 min, a missed cron start, an
outbox row queued 5 min), or on a timed job or call failing twice in a row (0306). The heartbeat URL
is the function secret `HEARTBEAT_URL_JOB_CHECK` (`supabase secrets set`, pasted by Brynne). Unset,
nothing is sent.

Every pg_cron call to an edge function goes through `private.call_fn`: it asks the function to answer at
once (`x-run-background`, handled by `serve()` in `_shared/errors.ts`) and waits at most 5 s, so no call
holds pg_net's queue and the reader's calls behind it (SOLAR-690, 29 Nov). `npm run test:state`
(scripts/cron-gate.mjs) fails if that changes. Before a release that touches a cron job, the live check:
`node load-test/v3/hold-check.mjs <api> <service key> <db url>` on the local stack with the 500-plant seed
and history queued (every call answered in under 5 s, the reader's groups started on time).

Server errors and events reach PostHog only where the function secret `POSTHOG_SEND=1` is set
(SOLAR-704): production holds it (`supabase secrets set POSTHOG_SEND=1 --project-ref <ref>`), a local
stack or staging never does, so their errors and events stay off the real project. Not a secret
value, but kept in the production secrets only.

## Database changes

**What goes where in a database change** (SOLAR-679 F5–F9). Numbered migrations in
`supabase/migrations/` are the only thing applied, locally and live.

| Change | Where |
|---|---|
| A function: new, changed, dropped | A migration with the whole `create or replace` (or `drop`), and its file `supabase/schemas/functions/<schema>/<name>.sql`, in one commit. Never `pg_get_functiondef` + `replace` (`npm test` fails). |
| Tables, columns, indexes, grants, policies, partitions, cron, triggers | A migration only. Supabase's diff does not track partitions or column grants, so these are not kept as declarative files. |
| Anything in `public` the app calls | Also `supabase/functions/_shared/database.types.ts`. |

After applying the migration to your own local database:

```bash
STATE_DB_URL=postgresql://postgres:postgres@127.0.0.1:<port>/postgres node scripts/db-files.mjs --write
```

`npm run test:state` (and CI on every push) runs `node scripts/db-files.mjs` without `--write`
on a database built from every migration. It fails when a function differs from its file, a
file has no function, or the types are stale. So a table-only migration changes no function
file, and a function changed in a migration but not in its file turns the run red. `create or
replace` cannot change a function's return type or argument names: drop it first in the
same migration. No two functions may share a name (one file each).

**Staging is local** (SOLAR-679 F10, F11; decided 2026-11-26: no paid staging project until
sign-ups open). `scripts/staging-local.sh [<folder holding supabase/>]` starts a fresh local
stack from every migration, turns on cron and pg_net, points the Vault secret `functions_url` at
the stack's own gateway, schedules the jobs (`private.schedule_jobs()`), starts the fake SunSynk
on :4400 and serves the functions. It takes `PAYSTACK_SECRET_KEY` (test keys only) and, to send
mail, `RESEND_API_KEY` with `NOTIFY_LIVE=1`. `scripts/staging-check.mjs` then signs up, links a
fake plant and checks cron called only this stack; CI runs both on every push.

- Pay with a test card in the app: Paystack's checkout page, option Success. Paystack refuses a
  `.test` email, so sign up with an `@example.com` one.
- Paystack's webhook needs a public address; the return to the app calls `/billing/verify`, so
  most runs need none. When one does: `cloudflared tunnel --url http://127.0.0.1:<api port>` and
  set the test webhook URL in Paystack to `<tunnel>/functions/v1/billing/webhook`.
- To rehearse a data move, copy production into a local stack of its own, never the other way:
  `supabase db dump --linked --data-only -f <scratch>/prod.sql`, then load it with psql. Delete
  the copy afterwards.
- Beside another local stack: copy `supabase/` to a folder of its own and give it its own
  `project_id` and ports in `config.toml` first.

**New tables, sequences and functions get no access by default** (0108, SOLAR-145).
Since 0108, and on Supabase from 2026-10-30, a new object in `public` is open to no
one but its owner, and service_role for functions. The migration that creates it grants
exactly what the app and the server need, in the same file:

```sql
create table public.foo (id bigserial primary key, ...);
alter table public.foo enable row level security;
create policy foo_read on public.foo for select to authenticated using (...);
grant select on public.foo to authenticated;            -- only what the app reads or writes
grant all    on public.foo to service_role;             -- edge functions and cron
grant usage, select on sequence public.foo_id_seq to service_role;  -- whoever inserts

create function public.api_foo() ... security definer ...;
grant execute on function public.api_foo() to authenticated;   -- anon only if signed-out pages call it
```

anon gets nothing unless a signed-out page needs it. A local `supabase db reset` replays
migrations the same way (`auto_expose_new_tables = false`), so a missing grant shows up
there as "permission denied" before it reaches production.

## Things that have actually gone wrong

**Pages returned 503 for hours.** Two consecutive runs failed inside
`actions/configure-pages` and `actions/deploy-pages` during an open GitHub.com incident,
while the status page still showed Pages as operational. Nothing to fix; re-run later.

**Confusing localhost for production.** The local stack looks identical and can hold
replayed fixture data. The version in **Settings** is the tell. Local runs on `:3003` /
`:3011` against Supabase on `127.0.0.1:55321`.

**Legacy API keys are disabled** on this project (since 2026-08-05). The old `anon` /
`service_role` JWTs return `401 Legacy API keys are disabled`. Use the publishable key,
or the `sb_secret_` key. `supabase projects api-keys` still prints the dead JWTs, so do
not trust it.

**Debug code nearly shipped more than once** — a `?skeleton=1` flag, CSS guide lines, and
a temporary branch inside `poll`. Grep before committing.

**Never point a seeding script at production.** Local fixtures replay real logged days
onto today; that must stay local.

---

## Rolling back (SOLAR-751)

Pick the smallest step that fixes it. Marks: **[ok]** needs Brynne's say-so each time, **[B]** Brynne does
it himself (a dashboard or a secret), **[read]** changes nothing. `REF=pmakzojwhouamawgszrc`.
Checked against the code at c3e8a68c, 2 Dec 2026. What was rehearsed is at the end.

### App

1. **[B]** Cloudflare → Workers & Pages → prince-solar-web-app → Deployments → the last good one → ⋯ →
   Rollback to this deployment. Production deployments only, up to 30 days back or the newest 100
   ([docs](https://developers.cloudflare.com/pages/configuration/rollbacks/); no CLI command for it).
   New page loads get it at once.
2. A tab already open stays on the bad version: it reloads only for a **newer** version
   (`watchRelease`, `public/plant-store.mjs`). So also **[ok]** `git revert` the bad change, set a higher
   version in both files, push, wait for the checks, `npm run release -- --frontend-only`. If a migration
   is pending that flag stops: release in full.
3. Don't go back past a release that dropped a database function the old app calls (0302 and 0309 did):
   step 2 only.

Check **[read]**: `curl -s https://app.princesolarhub.co.za/config.js | grep APP_VERSION`.

### Edge functions

Supabase keeps no older version to switch to; the old code is deployed again.

1. Quick, one function **[ok]**: `git worktree add <scratch>/good <good commit>`, then from that folder
   `supabase functions deploy <name> --remote=$REF --use-api`. A fault in `_shared/`: deploy every function that
   imports it. The old code must fit today's database (0302, 0309 again).
2. Then make it last **[ok]**: revert on main, a higher version, `npm run release`. Until then the next release puts the
   bad code back.

A bad `billing`: **[B]** `supabase secrets unset PAYSTACK_SECRET_KEY --remote=$REF` stops it while you work. Every
route answers 503, webhooks included; Paystack sends those again. Set it again within a day. A bad mailer:
**[ok]** `supabase secrets set NOTIFY_LIVE=0 --remote=$REF`. A changed secret is read at once, no deploy
([docs](https://supabase.com/docs/guides/functions/secrets)). A bad reader: **[ok]**
`select cron.alter_job(jobid, active := false) from cron.job where jobname in ('reader','reader-watch')`.

### Migrations

Fix forward: a new migration that corrects it, through the normal release **[ok]**. Never edit or
delete an applied file or its row in `supabase_migrations.schema_migrations`.

| Kind | Way back |
|---|---|
| Function changed | New migration with the old body, plus its file in `supabase/schemas/functions` |
| Table, column, index, grant, policy added | New migration that drops it, once no live code uses it |
| Cron job changed | Old command in `private.schedule_jobs()`, then call it. It updates a job in place and leaves a switched-off job off (a new job starts on); a dropped job needs `cron.unschedule` |
| Partition added | Leave it. Never drop one holding rows |
| Return type or arguments changed | Drop and create again in one migration; old app and functions break meanwhile |
| Rows deleted or rewritten, table or column dropped, partitions rolled up, secret or Vault row deleted | No reverse. Rows come from the dump taken before it (Before a release), else from a backup (below) |
| Half applied (a file outside a transaction, such as 0323) | Read what landed, then run it again if it says it is safe, else fix forward |

A reverse kept in `supabase/rollback/` ages: compare each function in it with today's file first
(`0305_reader_on_the_minute.sql` had an old `billing-run` until SOLAR-760; only the reader's lines may differ).

### The jobs' own stop (0339, SOLAR-760)

Cron's calls out (`private.call_fn`: renewals, emails, reader, history) and the jobs that delete (`billing-delete`, `history-delete`, `rollup-old-days`, `agg-minute-rollup`, `client-errors-trim`, `plan-link-names`) and `admin-snapshot` run only while `private.jobs_lease.until` is ahead.
Only a database function called from our edge functions moves it, 20 minutes at a time (`public.jobs_renew`: `job-check` every 5 minutes, the reader
every minute). A backup over 20 minutes old starts with it lapsed, so a restored copy or a clone deletes no plant, reading or error report and calls only `job-check` (old rows of the delete log and cron's log still go). A clone's
call renews production, never the clone: it stays off. In place, the function secret `JOBS_OFF=1` refuses that call (503), so it stays off until the secret goes.

- Not covered: jobs that only recompute or add rows (`plant-now`, `day-energy`, `alerts`, `plant-check`, partitions), the app, webhooks and owners' own
  actions. A restore nobody planned, without `JOBS_OFF`, turns itself on within 5 minutes. A backup from before 0339 was live has no table: on.
- Functions unreachable for 20 minutes pause these jobs. They go on again by themselves with the first `job-check` that gets through (a wrong Vault key or a switched-off `job-check` job keeps them off, and every call with them; check `until` moves after a release or a key change); the reader is off meanwhile, and so is
  its heartbeat (Better Stack mails).
- Stuck off: **[ok]** `delete from private.jobs_lease` (no row is on). Never on a restored copy.
- `JOBS_OFF=1` left on in production stops every job after 20 minutes; the function calls stop at once. Nothing else sets it.

### Restoring a daily backup

Pro keeps 7 to 8 daily backups, about 00:57 UTC; PITR is off. **Last resort.** In this order of choice:

- A. Rows lost or wrong, database up: fix forward, or copy the rows from a clone (the restore test below).
  Nothing made since the backup is lost.
- B. Database gone or wrong throughout: restore in place. Below.

**Lost by B**: everything written since the backup, up to 24 h (say T = the backup's time). Sign-ups, password
changes, sessions (people sign in again), linked logins and plants, plan and plant choices, settings, unsubscribes,
blocked addresses, share claims, payments, refunds, disputes, cancels, deletes, notices, and the plan jobs'
renewals of that morning (04:01 to 05:58 UTC, after the backup). Not lost: function code and secrets, Auth settings, Vault's
key ([an in-place restore keeps it](https://supabase.com/docs/guides/database/vault)), the site, Paystack, Resend. The project is
[down while it runs](https://supabase.com/docs/guides/platform/backups), longer for a bigger database.

**What goes wrong if it is simply restored** (seen in the rehearsal or in the code): cron starts with the database; the daily run charges
again every renewal already paid since T; a webhook or page return for a payment made since T is
**refunded by itself** (`unknown_account`); refunds already sent are sent again; deleted accounts are back; cancels are gone and will
be charged; mail already sent goes out again; and a new email can be dropped silently, because queue ids start
again at T and Resend answers a key it has seen (`ms-<id>`, 24 h), which we count as sent.

#### 1. Stop, before the restore

1. **[read]** Write down the time, the backup chosen (`supabase backups list --remote=$REF`), the live version,
   `select status, count(*) from plants.logins group by 1`.
2. **[B]** Auth → sign-ups off ("Allow new users to sign up"). Auth has no switch for password changes: one made in the window is lost.
3. **[B]** Integrations → Data API → **Enable Data API** off ([docs](https://supabase.com/docs/guides/api/securing-your-api)).
   Every function reaches the database through it, so the app, reader, renewals, emails and webhooks stop.
4. **[B]** Second lock, outside the database: `supabase secrets unset PAYSTACK_SECRET_KEY --remote=$REF` (the key is in Paystack);
   **[ok]** `supabase secrets set NOTIFY_LIVE=0 JOBS_OFF=1 --remote=$REF` (JOBS_OFF: above; leave it on until 4.3).
5. **[ok]** If the database answers: `select cron.alter_job(jobid, active := false) from cron.job`. Then drain: 3 minutes, and after them `select count(*) from net.http_request_queue` and `select count(*) from pg_stat_activity where application_name like 'pg_cron%' and state = 'active'` are 0, and the function logs show nothing running. A worker may still finish a charge it holds: the list in 3 runs to the minute the key is back, not to the dump.
6. **[ok]** If it answers, dump everything but readings, outside the repo: `<f>` = `~/Backups/prince-solar/<date>-pre-restore/data.sql` (folder `chmod 700`). **This file decides
   step 3.** Leaving out a partitioned table doesn't leave out its partitions: each is named. Build `<x>` first **[read]** (Before a release has the query), then
   `supabase db dump --remote=$REF --data-only -s billing,auth,plants,private,msg,history,public -x <x> -f <f>`.
   Exit code 0, and it holds `billing"."payment_attempts` and `auth"."users`. It holds personal data and live login tokens.
7. **[B]** Better Stack: pause job_check.

Check **[read]**: `api_health` (After it) no longer answers `stale`; a POST to `https://$REF.supabase.co/functions/v1/billing/webhook` answers 503
`payments not set up`. Not both: don't restore.

#### 2. Restore

1. **[B]** Dashboard → Database → Backups → the backup → Restore (the CLI and API restore PITR only). Note the minutes.
2. **[ok]** As soon as it has begun, the stop loop. It succeeds only on the restored database (the old one has no active job left, step 1.5):
   `until supabase db query --remote=$REF --yes "do \$\$ begin if not exists (select 1 from cron.job where active) then raise exception 'not the restored database'; end if; perform cron.alter_job(jobid, active := false) from cron.job; end \$\$"; do sleep 1; done`
   Step 1.5 wasn't possible: tell the two apart by a row made since T.
3. Jobs may run before the loop gets in; `private.jobs_lease` (above) keeps the deletes and the calls off when the backup is from after 0339: `select until < now() from private.jobs_lease` is true. No table or row: `billing-delete` (minutes ending 4 or 9), `history-delete` and, at 04:48 UTC, `client-errors-trim` are the risk (`plan-link-names` at 04:51, which clears old names, and `admin-snapshot`, which only writes its own table, stop with the lease too).
   **[read]** `select j.jobname, d.status, d.start_time from cron.job_run_details d join cron.job j using (jobid) where d.start_time > '<T>' order by 3`, and
   `select * from private.history_delete_queue`, `select * from private.history_delete_log where <newer than T>`, `select plant from billing.plant_facts where history_purged_at > '<T>'`.
   A plant wrongly deleted: restore again (the backup is still there), before step 3.
4. **[ok]** Migrations released since T: `supabase db push --remote=$REF`, then switch the jobs off again (a new job starts on). `select private.ensure_partitions()`.
5. **[ok]** `delete from auth.sessions`: an old session must not work again; everyone signs in.
6. `select name from vault.secrets where name in ('service_role_key','functions_url')` gives 2; rotated since T: [B] puts the new key in.

#### 3a. The dump was made and its rows are sound: load it whole

Use this unless those rows are the damage. It brings back the money, accounts, deletes, cancels, choices and mail already sent exactly, queue ids included (the
rehearsal's fingerprints were equal). **[ok]**, one transaction, on the restored database at the same migration as the dump:

```sql
begin;
set session_replication_role = replica;
do $$ declare t record; begin
  for t in select n.nspname, c.relname from pg_class c join pg_namespace n on n.oid = c.relnamespace
            where c.relkind = 'r' and not c.relispartition
              and (n.nspname in ('billing','plants','private','msg','history','public')
                   or (n.nspname = 'auth' and c.relname in ('users','identities','sessions','refresh_tokens')))
              and n.nspname || '.' || c.relname <> all (string_to_array('<x>', ','))
  loop execute format('delete from %I.%I', t.nspname, t.relname); end loop;
end $$;
-- the dump's lines, without its last RESET ALL
commit;
```

Through psql on the database's own connection (`-v ON_ERROR_STOP=1`; [B] gives the password by a private card). Any error: rollback, stop. The dump also holds other auth tables
(`schema_migrations`, `audit_log_entries`...): keep only `users` and `identities` of `auth` (nobody has MFA: not offered; if that changed, its tables too). Triggers were off, so then:

- The dump has sessions? `delete from auth.sessions` again.
- Login tokens made since T aren't in Vault: those logins must be linked again. `update plants.logins set refresh_secret_id = null where refresh_secret_id is not null and not exists (select 1 from vault.secrets s where s.id = refresh_secret_id)`.
- Tokens of people who deleted their account: `delete from vault.secrets s where s.name like 'brand_refresh%' and not exists (select 1 from plants.logins l where l.refresh_secret_id = s.id)`.
- Readings of plants gone since T: in every table of `<x>`, no row whose `plant_id` isn't in `plants.plants`; delete those. Readings of a plant whose `billing.plant_facts.history_purged_at` is after T:
  the rows up to then are back; set `private.history_delete_queue` for it, or the purged history stays.
- Payments that came in after the dump (Paystack): put each back by 3b.

#### 3b. No dump, or its billing rows are the damage: by hand

The money is rebuilt from Paystack (Transactions, Refunds, Disputes since T: [B] exports), the change and delete mails in Resend, PostHog and the
function logs. **Until every item is done Paystack stays unset and the Data API stays off.** A payment left out is refunded by the code when its webhook comes again.
Work one account at a time, oldest event first, **each event settled before the next**: a later plan choice, cancel or
downgrade changes what an earlier payment can apply to. One event, one transaction **[ok]**; `at` is Paystack's time:

```sql
do $$ declare i jsonb; t jsonb; r jsonb; a uuid := '<account>'; begin
  i := billing.start_checkout(a, '<home|family>', '<month|year>', null, array[<plants>]::bigint[], '<at>');
  t := billing.begin_attempt((i->>'invoice')::uuid, '<card_page|saved_card, as in Paystack>', '<at>', a);
  if (t->>'amount_minor')::int is distinct from <cents> then raise exception 'amount differs'; end if;
  update billing.payment_attempts set reference = '<psh_>' where reference = t->>'reference';
  r := billing.apply_payment('<psh_>', '<Paystack verify answer: status, reference, amount, currency, paid_at, customer, authorization>'::jsonb, '<at>');
  if r->>'action' <> 'applied' or r->>'kind' <> 'purchase' then raise exception '%', r; end if;
end $$;
```

The kind in the last check is `purchase` here; `renewal`, `upgrade`, `owed` or `card_check` for the others.

| Event | In place of the `start_checkout` line |
|---|---|
| Renewal by the daily run | both lines (`start_checkout`, `begin_attempt`) are replaced by one: `t := billing.run_one('<subscription>', '<at>')->'charge'` (null: stop, see why); kind `renewal` |
| Bill paid by the owner | `i := billing.pay_now(a, '<at>')`; check `kind`: money taken back comes first |
| Plan moved up | `i := billing.upgrade(a, '<plan>', null, array[...]::bigint[], '<at>', p_interval => '...')` at the time of the quote, not of the payment; a waived one has no payment |
| Card changed | `i := billing.start_card_check(a, '<at>')`; kind must be `card_check`. It makes a refund row: record it at once, next line |
| Refund | `billing.record_refund_event('<psh_>', '<status in Paystack: pending, processed, failed>', '<refund id>', <cents>, null, '<at>')`. A hand refund, partial above all, only under its own id |
| Dispute | `billing.record_dispute('<psh_>', 'charge.dispute.create', '<status>', false, null, '<at>', '<id>')`; resolved: `charge.dispute.resolve`, lost or not, cents. A payment that can't be matched: its `refund_due` line (below) first, then this; the other way round the dispute is lost and the refund goes out |
| Reversed | settle it as success first, then `apply_payment` with status `reversed` |
| Cancel, undo, downgrade, interval, plants | `billing.cancel`, `undo_cancel`, `downgrade`, `switch_interval`, `set_chosen_plants` with `'<at>'` |
| Plan given for free | `billing.given_plan('<account>', 'give', '<end>', <places>, '<why>', false, '<at>')` (extend, end alike; SOLAR-767), before a payment or booking that came after it |
| Plan booked for a free plan's end | `billing.start_checkout('<account>', '<plan>', '<month or year>', null, array[...]::bigint[], '<at>', p_book => true)`; its card check is the row above |
| Account deleted | last, after what cleared its way (cancel, dispute closed): `begin; select set_config('request.jwt.claims', json_build_object('sub','<user id>','role','authenticated')::text, true); select public.api_account_delete(); commit;` |

Try still open in Paystack: the same try without `apply_payment`, so the daily run asks Paystack. Account made since T: the person comes back in 4.1, signs up again, links (the billing row is made then), and the payment is settled on it before 4.2. Not back in the time Brynne sets: refunded as below. Plant not linked yet: `'{}'` settles the money, but **no plant is protected from the delete job**: leave `billing-delete` off until it is chosen. A saved card comes back
only with the `authorization` part; without it the owner adds the card. **Can't be made to match exactly (an old offer price, a missing quote): it is refunded (Brynne, 2 Dec 2026), by the code's own path, never by hand: `select billing.refund_due(null, '<psh_>', null, 'ZAR', 'unknown_account', now())`. The billing run sends it in 4.6, and a webhook for it finds this row. Its plan is not given; the owner is told.** A saved card that is gone: the owner adds it again. Unsubscribes and blocked addresses: again, from the logs and Resend.

Then, before any new mail row: `select setval('msg.outbox_id_seq', last_value + 1000000) from msg.outbox_id_seq`, the same for `public.email_queue_id_seq` and `plants.plant_id_seq`.
(Do this at 2.4 if 3b will be used.) Queue what is due while mail is off: `select public.email_sweep()`, `select billing.outbox_sweep()`. Compare `select id, kind, user_id, created_at from msg.outbox where status = 'queued'`
with Resend; those that went out: `update msg.outbox set status = 'sent', done_at = now() where id in (...)` (**sent**, not dropped: an "is back" mail needs its "is down" mail to be sent). Leave the rest.

#### 3c. Check, both ways, before anything is on **[read]**

- Every Paystack success since T has its reference in `billing.payment_attempts`, status `success`, or a `billing.refunds` row `unknown_account`: same count, same total, by reference. Every refund and dispute too. Every cancel mail since T: `cancel_at_period_end` is true. Every `account_deleted` mail: no such `auth.users` row.
- `do $$ begin raise exception '%', billing.run(); end $$` (the error is the answer; it rolls back). It must not say `busy`; 300 charges means there are more: the rest can't be seen, stop. References in it are new: match each `charge` by its card email and amount, and each refund by its payment, against Paystack since T. Made already means one was missed.
- `do $$ begin perform public.jobs_renew(); raise exception '% queue %', billing.delete_due(), (select jsonb_agg(plant_id) from private.history_delete_queue); end $$` (rolls the renewal back too): `busy` is empty, `deleted` and the queue hold only plants that should go.

#### 4. On again, in this order. Wrong: turn the last one off.

1. **[B]** Data API and sign-ups on; Paystack key and mail still off, `JOBS_OFF` still on, jobs inactive. The app opens as the test account; paying answers 503. Owners whose account came after T come back here; settle their payments (3b), then 3c again.
2. **[B]** Paystack key set (dashboard → Edge Functions → Secrets): webhooks start. Check: `select billing.alerts()`; no `unknown_account` in `billing.refunds` that isn't on the list. Then [B] Paystack → Webhooks: [retry](https://support.paystack.com/en/articles/10609026) what failed in the window; a repeat is safe. How long Paystack retries by itself was not read in its docs.
3. **[ok]** Note `until`. `supabase secrets unset JOBS_OFF --remote=$REF`, then `select cron.alter_job(jobid, active := true) from cron.job where jobname = 'job-check'`; within 5 minutes `until` has moved on and is ahead of now. It stays so from here, so every other job is held by `active` alone: keep the order.
   Reader **[ok]**: `select cron.alter_job(jobid, active := true) from cron.job where jobname in ('reader','reader-watch','plant-now','plant-sync','plant-check','alerts','temps')`.
   Check in 5 minutes: a reading under 5 minutes old per chosen plant; logins by status against 1.1 (SunSynk may refuse a token from before T: those link again).
4. History **[ok]**: `history`, `history-check`, `history-totals`, `history-trim`, `day-energy`, `rollup-old-days`, `agg-minute-rollup`, `ensure-partitions`, `purge-cron-log`, `client-errors-trim`, `plan-link-names`, `admin-snapshot`, `error-mail`.
5. Mail **[ok]**: look at the queue once more, `NOTIFY_LIVE=1`, then jobs `notify-email`, `notify-push`. Read Resend for 15 minutes.
6. Last **[ok]**: 3c's two previews again, then `billing-run` (not 04:00 to 06:00 UTC; watch the next morning's run), then `billing-delete`, `history-delete`, `history-delete-slow`. `select count(*) from cron.job where not active` is 0.
7. [B] Better Stack on. Delete the dump after 30 days. Mail owners who lost something **[ok]**.

**Readings gap** (T to the reader's return). Fills itself: minutes and extras from the brand for the last 14 days
(`history-check`, 04:06, 10:06, 16:06, 22:06 UTC, or `select history.check_queue()`), kWh totals, day figures. Doesn't: the raw per-inverter minutes the
brand doesn't keep, alerts and grid notices for events in the gap, days older than 14 and rows of plants unlinked since. A plant
linked since T needs the owner to link again, then imports 60 days.

### Restore test (SOLAR-751 part 2, not started)

**Decided by Brynne, 2 Dec 2026: yes to the clone of a real backup, risk below accepted. Not before 13:35 SAST on 3 Dec 2026, and only on a go.**

Goal: prove one real backup starts, whole, and how long it takes. The backups are physical: they can't be downloaded
([docs](https://supabase.com/docs/guides/platform/backups)), so the only way off production is Supabase's
**[Restore to a new project](https://supabase.com/docs/guides/platform/clone-project)** (Pro includes it; beta). No new service, but a second project
for an hour or two.

- **Uses**: a second project in our organisation, same region, compute and disk size as production.
- **Costs**: by the [started hour](https://supabase.com/docs/guides/platform/manage-your-usage/compute): Micro $0.01344, Small $0.0206; 8 GB of disk included. 2 hours: about $0.03 to $0.05
  at those sizes. The monthly credit is already used by production. The screen shows the price before it starts: over $1, stop.
- **Loads production**: the restore reads stored backup files, not the database. But the clone **copies Vault's key and the cron jobs**, and its
  `functions_url` points at production. Until they are stopped each clone job calls production's functions with a good key.
  Nothing in the docs lets a clone start with cron off. What a second call does, from the code: the reader's minute is claimed once (`poll_run_started`), a renewal's try is written under a lock before it is charged, mail rows are leased. So it repeats production's own jobs, on production's own rows; not proven with the live functions. If the backup is from after 0339 was live and over 20 minutes old, the clone calls only `job-check` (The jobs' own stop), and the risk is that alone; check `private.jobs_lease` first. An older one carries the whole risk.
  So: not 03:30 to 06:30 UTC, not on a release, stop within a minute, and read production's `job-check` afterwards.
- **Say-so**: create, every query on the clone, and the delete. [B] presses create and delete.

Steps, with a clock: note the clone's ref and the start time.
1. [B] production → Database → Backups → Restore to a New Project → the newest backup.
2. At once, in a loop until it answers (`$CLONE` is its ref; never production's):
   `until supabase db query --remote=$CLONE --yes "drop extension if exists pg_cron cascade; drop extension if exists pg_net cascade; delete from vault.secrets where name in ('service_role_key', 'functions_url')"; do sleep 2; done`
   Check `select count(*) from pg_extension where extname in ('pg_cron','pg_net')` is 0. [B] Data API off on the clone. Time it: minutes from start to the loop's answer is **time A**.
3. **Pass bar**, all of it: the newest `supabase_migrations.schema_migrations` is the one live at the backup; `node scripts/db-files.mjs --live` with
   `SUPABASE_PROJECT_REF=$CLONE` from that release's commit passes; newest reading within 5 minutes before the backup; row counts of `auth.users`, `billing.accounts`, `billing.subscriptions`,
   `billing.invoices`, `billing.payment_attempts`, `plants.plants`, `plants.login_info` equal production's at that time (compare with Brynne's numbers only; counts, no rows); day partitions there and ahead; foreign keys valid
   (`select count(*) from pg_constraint where not convalidated` as on production); one Vault row decrypts (`select decrypted_secret is not null ... limit 1`: true, never the value). A fail is a finding, not a repeat.
4. Time B: step 2 to the last check. Time for a real restore = A + steps 1 to 4 above; note the database size (`pg_database_size`).
5. **Delete** the same day: [B] Settings → General → Delete project. Deleting removes its data and
   [its backups](https://supabase.com/docs/guides/platform/backups). Check `supabase projects list` hasn't it; nothing downloaded to the Mac, no dump. Proof goes on SOLAR-751: times, sizes, counts, pass or fail.

### Rehearsed and not

Rehearsed 2 Dec 2026 on a throwaway local database (Postgres 17.12, 0323, made-up accounts): a physical copy restored with its cron jobs, Vault (with the key, and unreadable without it),
14 partitions and 1,440 minute rows; all 25 jobs stopped 0.5 s after the database answered and none called out in the next minute; `schedule_jobs()` left them off; the four faults above (second charge, auto-refund, repeated
refund, deleted account back, reused mail ids); 3a: the dump loaded whole, after which plans, tries, refunds, seats, events, users, mail rows and the mail id counter were identical to before (8 fingerprints); 3b: a plan, a renewal, a refund, a dispute, a cancel and a delete put back, ending with the same account states and period end and empty `charges` and `refunds`; a new plan with no plants, an upgrade and a card change settled; the stop loop refusing an already stopped database; the partition left-out list; jobs on again; the clone's stop; the two previews; a reverse of 0305 and forward again.

SOLAR-760, same day, local stack with the real edge functions, cron and pg_net, 0339: a normal stack signs up, links and is read; a restored copy (lapsed row) with `JOBS_OFF=1` ran 7 minutes: 1 call, `job-check`, 503,
a due plant and a queued history kept, `billing-delete` ran and did nothing; secret removed: on after 64 s, all calls back, the queue deleted; Run again on the reviewed code (390 s off, then on). A clone beside it ran 400 s: 1 call (`job-check`, 202), its rows
kept, its row still past, production's renewed. The dump command without the names kept a readings row and a strings row from partitions, with them none. The 0305 reverse keeps `billing-run` at every 3 minutes; forward again gives today's.

Not rehearsed: Supabase's own restore and how long it takes, Data API off and whether the restore keeps it off, the secrets and the edge functions' calls to Paystack (answers were made up), Cloudflare's rollback, function
redeploy, SunSynk refusing an old token, 3a on Supabase itself (its role may be refused a table) or with readings cleaned after, partial and lost-dispute put-backs, any of it by the size of production.

## Bounce webhook (SOLAR-679 F13)

Mail to an address that bounced for good, was marked as spam or is on Resend's block list is
dropped ("address blocked", 0281). Resend tells us through `resend-webhook`. Set up once, after
0281 is pushed:

1. `supabase functions deploy resend-webhook` (verify_jwt is off in `config.toml`).
2. Resend → Webhooks → Add: URL `https://pmakzojwhouamawgszrc.supabase.co/functions/v1/resend-webhook`,
   events `email.bounced`, `email.complained`, `email.suppressed`.
3. Copy its signing secret (`whsec_...`) and `supabase secrets set RESEND_WEBHOOK_SECRET=<it>`
   (paste it yourself). Without it every call gets 503 and Resend retries for a day.

Let an address through again: `delete from private.mail_blocked where email = '<lower case>'`.

## Going live

Production runs on the Paystack live key, `PAYSTACK_TEST_USERS` is not set, and the live-mode
webhook URL is set (SOLAR-752, 2 Dec 2026: the key by evidence, the URL seen in the dashboard on 1 Dec).
Test and live modes keep separate webhook URLs; live's is
`https://pmakzojwhouamawgszrc.supabase.co/functions/v1/billing/webhook`. Without it refunds and
disputes never arrive. Left for launch, in this order (SOLAR-756), each on Brynne's say-so and read back after:

1. `supabase secrets unset TESTER_USERS TESTER_EMAIL_PATTERN`, or a tester can link again. Nothing to paste.
   Read back: `supabase secrets list` no longer shows either name.
2. Remove the test accounts (brynneprince98+test and +testN only), their fake SunSynk logins (`name@mock`,
   SOLAR-270) and fake plants. Real testers (any other address) keep their account, fake logins and
   plants; a test account with a real login or plant stays; every bill and payment stays:
   `supabase db query --linked -f scripts/sql/go-live-tester-cleanup.sql`.
   That is the dry run: it lists each account. The top of the file says how to run it for real (SOLAR-750).
   It refuses while a test account's plan runs (+test2's cancelled plan ends 10 Dec 2026).
3. DONE 10 Dec 2026 (SOLAR-756). Sign-in redirect list (Dashboard → Authentication → URL Configuration → Redirect URLs): keep only
   `https://app.princesolarhub.co.za/**` and `https://admin.princesolarhub.co.za/**`. Take off
   `http://localhost:3003/**`, `https://app.princesolarhub.com/**` and `https://admin.princesolarhub.com/**`
   (.com 301s to .co.za since SOLAR-190). Site URL stays `https://app.princesolarhub.co.za`.
   Read back: `GET /v1/projects/<ref>/config/auth`, field `uri_allow_list`.
4. Sign-in mail limit (Dashboard → Authentication → Rate Limits → emails sent per hour): stays 30 an hour for
   the whole project (Brynne, 6 Dec 2026), until real sign-ups show it's too low. It can't be above what the
   SMTP provider's plan sends. Read back: field `rate_limit_email_sent` is 30.
5. Settings go with an account (SOLAR-749): first `reports/solar-749-first-run.sql` (read only, the list the first run takes),
   then `update public.app_config set value = 1 where key = 'LET_GO_ON'`,
   and in the same release the two privacy.html lines that say a plant's name, settings, location and
   equipment stay (wording agreed 6 Dec 2026, on SOLAR-749).
6. LATER, NOT AT LAUNCH (Brynne, 6 Dec 2026): sign-in mail stays on Resend until we outgrow Resend's free tier.
   When that day comes, sign-in mail moves to Infobip (SOLAR-658). Account ib58083, admin@ (Theron Chrome).
   Brynne makes and pastes the keys himself; nothing is pasted in chat:
   1. [B] Infobip → Developer tools → API keys: a new key, scope `email:message:send` only. Paste it in Supabase
      Dashboard → Authentication → Emails → SMTP Settings → Password. Same screen: host `smtp-api.infobip.com`,
      port `587`, username `App`, sender `noreply@princesolarhub.co.za`, name `Prince Solar Hub`. Save.
      Read back (a dashboard save has written back a stale host before): `GET /v1/projects/<ref>/config/auth`,
      `smtp_host` is `smtp-api.infobip.com`, `smtp_port` 587, `smtp_user` `App`.
   2. [B] A second key, scope email logs read only. `supabase secrets set INFOBIP_API_KEY=<it>` in his own terminal.
      Then `supabase secrets set INFOBIP_BASE_URL=https://<account>.api.infobip.com` (the base URL on Infobip's
      home page; not a secret). job-check reads both on its next start: no redeploy (the check is in v0.78 already).
   3. A reset to +test: arrives from noreply@princesolarhub.co.za, links rewritten through `tracking.ib58083`, DKIM
      `ib-smtp1`, SPF and DMARC pass.
   4. One sign-up to an address that bounces: within the hour job-check fails `signin-email` and admin@ gets one mail.
   5. privacy.html, "Who receives your data": Infobip delivers sign-up, password reset and password changed mail;
      Resend the rest. Same release as the switch; wording through control first.
   Back to Resend if Infobip fails: the SMTP settings of SOLAR-657 (`smtp.resend.com`, 465, user `resend`).

### Promises in the terms that no code keeps (SOLAR-748)

terms.html promises these; nothing in the code does them, so they are done by hand from launch on.

1. **Yearly plan ended early** (an owner emails to end it sooner): the plan ends 20 business days after
   the email (South African public holidays don't count). Refund the unused full months less one month's
   price; part months are kept. Nothing to refund: say so in the reply. On the end day, not before, in
   this order (SOLAR-831): first the partial refund in Paystack's dashboard, recorded with
   `billing.record_refund_event` as in the table under 3b; then straight after, within 15 minutes,
   `select billing.end_sub('<subscription>', now(), 'ended_early', now(), 'hand')` (`end_sub` ends the plan
   at once, whatever date it is given). A hand refund's email waits 15 minutes, so it is read after the end. `end_sub` refuses an early end while two or more full months are
   left and no hand refund of the final year's payment is recorded in the 24 hours before the end. Reply to the owner with the
   end date and the amount. The refund email then says "Your Home yearly plan ended on 6 Dec 2026. We
   refunded the unused months, less one month." (plan and date from the data); the "plan has ended" email,
   whose title names the end, says "We refunded the unused months, less one month. Readings have
   stopped." Nothing refunded: neither has the refund line.
2. **Price change**: email every owner on a paid plan at least 30 days before a new price applies.
   No code sends this mail; send it from hello@ before the price row changes.
3. **7-day cooling-off**: the terms say it ends when the plan starts, at the buyer's request. An owner
   who asks for it inside 7 days of paying: refund in full by hand and end the plan as in 1, or answer
   with the terms' line. Brynne decides each case.

Fake SunSynk logins came back for testers on 2026-11-10 (SOLAR-477). Each function that
calls SunSynk answers a `name@mock` login itself (`_shared/mock-fetch.mts`, SOLAR-637; the
`mock-sunsynk` function was deleted in SOLAR-669), and only user ids in the `TESTER_USERS` secret may link `name@mock`
(`scripts/set-test-users.sh` sets it; today the +test account), or whose confirmed email
matches the `TESTER_EMAIL_PATTERN` secret (a regular expression; today every
brynneprince98+testN@gmail.com). Email sign-up must stay confirm-first, or anyone could
claim a matching address. Everyone else gets
"SunSynk rejected those credentials". Billing ignores the list: testers pay on the live
key. To switch it off: the two steps above.

Tester events (`upgrade_done` and the rest) are in PostHog under the tester's user id;
filter that id out of sales numbers.

## Billing switch-over (SOLAR-641)

Done on production 2026-11-23. History only: 0271 (SOLAR-666) dropped `billing.switch_on` and
`billing.start_delete_job` and makes the billing cron jobs itself.

The new `billing` schema (migrations 0240 on) ships empty and unused. Backend first,
frontend second, in this order:

1. Push the migrations (0240 to 0247): `supabase db push --linked`. Nothing changes what runs
   today: the new tables stay empty, the old RPCs answer as before, and every new rule
   waits for `billing.switch_on()`.
2. Deploy the functions that read the new state but fall back to the old rules until the
   switch: `supabase functions deploy poll recover sync-plant-energy job-check link-sunsynk claim-share notify`.
   link-sunsynk and claim-share also write each new login and claim into the new tables;
   notify sends `billing.outbox` only after the switch.
3. Turn the old billing job off (`select cron.unschedule('billing-run')`) and stop new old
   payments: `supabase db query --linked "select billing.pause_old('new_payments')"`. Pay and
   plan changes on the old screens now answer an error; links and readings carry on. Settle or
   refund the old payments still open, until
   `select count(*) from private.billing_charges where status = 'pending'` is 0. Step 6 turns
   the job back on for the new billing function.
4. Copy today's accounts, once: `supabase db query --linked "select billing.copy_from_old()"`.
   A rerun keeps each account's id and clears only the events the copy wrote, so it is safe
   until the first payment lands in `billing.invoices`; after that it refuses. Saved cards
   come across, so renewals keep charging them. Old charges still open, or settled in the
   last 120 days, come across with their Paystack reference: a webhook or a return from the
   card page after the switch is applied under the new rules (or refunded if stale there),
   not refunded as unknown. An old one still open after step 3 is fine. At any age, the copy
   also brings across what is still unresolved: a refund not done (asked: pending; owed:
   retried by the new job; 7 tries made or hello@ told: left for a hand refund), an open
   dispute (blocks deleting the account) and a lost dispute not yet charged (owed on its
   bill). The copy does not refuse for any of them. Its answer counts them (`refunds`,
   `refunds_to_send`, `disputes_open`, `owed`). Every settled old reference, at any age, is
   kept in `billing.old_references` (`old_references`): Paystack sending an old paid one
   again is answered as already applied, never refunded; a first dispute on one brings its
   bill and try back, so it blocks a delete while open and is owed if lost. A switch to yearly
   already paid (`prepaid_on` on the billing date) copies as the yearly plan from that date to
   a year after it, with nothing charged on it; the paid switch's bill is that year, so a lost
   dispute ends it. Before step 4, count them:
   `select count(*) from private.billing where prepaid_on is not null`; in step 5 check each
   one is yearly with that start and end date.
5. Compare `billing.account_state` for each account with today's screens, next charges and
   poll decisions. By hand: the old refunds that failed and now wait for a hand refund,
   `select * from billing.refunds where reason = 'manual' and status = 'failed'`. Each one is
   paid back from the Paystack dashboard; the copy never sends them.

   Before step 6 (go-live review, 2026-11-23):
   - Backup, kept outside the repo: `supabase db dump --linked --data-only --schema private,billing,public -f ~/backups/solar-pre-switch-<date>.sql`.
     Note the time. Supabase's daily backup is the second copy.
   - Alerts reach admin@: in PostHog (the admin@ Chrome), the alert on `job_check_failed` is on
     and emails admin@, and the error-tracking destination (`error-alert`) is on. A repeated
     `billing_command_failed`, `run_charge_failed` or `webhook_failed` then arrives as an email.
     Since SOLAR-682 `error-alert` counts what PostHog sends and mails by the rules in
     reports/rework-step-4-messages.md (E1-E6), from its own cron job `error-mail`.
   - One person watches from step 6 until the first billing run after it (04:00 to 06:00 the
     next morning) has a heartbeat: `select * from billing.job_heartbeats where job = 'billing-run'`.
   - Agreed: going back (below) is allowed until step 7 or the first new payment, whichever
     comes first. After that, fix forward.
6. The switch, in this order, so no billing email is sent twice or lost, and no change made
   since step 4 is lost (logins, plant choices and payments made since the first copy are in
   the old tables only):
   1. Freeze the old billing tables: `supabase db query --linked "select billing.pause_old('all')"`.
      From here every write to them fails ("billing is paused for an update"): linking a login
      and the old billing function answer an error, and Paystack sends a refused webhook again
      later. Keep this window to a few minutes.
      Then empty the old wipe queue, which stands down once switched and would otherwise keep
      its plants forever. Run the call on its own, not inside `begin; ... commit;`: it commits
      after each plant.
      `supabase db query --linked "call private.purge_plants()"` (answers `CALL`), then
      `supabase db query --linked "select count(*) from private.plant_purge"` must say 0.
      Not 0: run the call again; still not 0, `select billing.resume_old()` and find out why
      before step 2. (Tried 2026-11-23 on the local database with `--local` and one queued
      plant: `CALL`, then 0.)
   2. Copy again and switch in one transaction:
      `supabase db query --linked "begin; select billing.copy_from_old(); select billing.switch_on(); commit;"`.
      If either fails, nothing is switched: `select billing.resume_old()` and start step 6 again.
      Then `supabase db query --linked "select count(*) from private.plant_purge"` again: still 0.
      Not 0: a plant was queued between the call and the switch, and the old wipe no longer
      runs for it. Note its id on SOLAR-641 and look at that plant before step 3.
   3. `supabase functions deploy billing`. The billing function reads and writes the new tables
      (through `public.billing_v2`).
   4. Resume: `supabase db query --linked "select billing.resume_old()"`. The old tables are no
      longer the record; old paths that still write them (linking) work again. The old screens'
      plan and plant changes stay refused (`switch_on` revoked them): an app tab opened before
      the switch errors there until it is reloaded.

   `switch_on` refuses while `billing.accounts` is empty (step 4 not run). It turns reading,
   deleting and history fetches over to the new state, turns the old jobs off (`unpaid-delete`,
   `plant-wipe`, `plant-purge`, `free-trim`, `free-week-mail`, `offer-end-mail`,
   `card-expiry-mail`; the old plant wipe, stop wipe, unpaid delete and the old run's drop also
   do nothing once switched, whoever calls them), schedules `billing-history` (every minute,
   `recover?queue=1`; the new delete job waits for step 7), and turns `billing-run` back on
   (stopped in step 3), now calling the new billing function. From then
   on the old billing, free-week and history emails are not queued (0247
   `email_queue_old_billing`); notify sends their replacements from `billing.outbox`, each
   checked against the account's state when it goes. To check it:
   `select billing.alerts()`, `select * from billing.job_heartbeats` and
   `select key, status, drop_reason, count(*) from billing.outbox group by 1, 2, 3`.

   Right after step 6, before step 7, for each of today's accounts: `billing.account_state`
   shows the plan, interval, next charge date and amount, and chosen plants noted in step 5;
   `select billing.alerts()` is `[]`; `billing.job_heartbeats` has `history` from the last 10
   minutes; Better Stack's job_check heartbeat is up; each chosen
   plant has a reading under 5 minutes old. Any of these wrong: go back (below), then find out why.

   If the switch has to be undone (before step 7 and before any payment in the new tables):
   1. Stop new payments, on its own: `supabase db query --linked "select billing.pause_payments()"`.
      From here no new try starts, the daily run charges nothing, and Paystack's notices and
      card-page returns are refused (Paystack sends a notice again later, to whichever billing
      is live then).
   2. `supabase db query --linked "select billing.switch_off()"`. It refuses when a payment,
      refund or Paystack notice has landed in the new tables since the switch, or a cancel,
      downgrade, interval switch or account delete was booked there ("fix forward"),
      or when a try since the switch is still open ("verify it first": the pause also stops it
      being settled, so run `billing.resume_payments()`, wait until it settles or Paystack says
      it failed, then decide again from step 1). Fix forward means: stay switched and start
      payments again, `supabase db query --linked "select billing.resume_payments()"`. Otherwise it
      puts the old jobs back as they were, stops `billing-history` and `billing-run`, lets the
      old screens' plan and plant calls work again, and answers: how many plants were deleted
      since the switch (only by an owner's own stop or login removal: the delete job has not
      started), and `since_switch`, the logins, share claims and plant choices made since the
      switch. Those went to the new tables only: for each, ask the owner to link the login,
      claim the plant or choose the plants again once the old billing is back.
   3. Deploy the old billing function from `main` before the merge: `git worktree add /tmp/solar-old <old main sha>`,
      then `supabase functions deploy billing` from that folder.
   4. Only then the daily run again:
      `supabase db query --linked "select cron.schedule('billing-run', '*/5 4-5 * * *', \$\$select private.call_fn('billing/run', '{}', 120000)\$\$)"`.
   5. `supabase db query --linked "select billing.resume_old()"` if the old tables are still paused.
   The old tables were frozen at step 6.1 and took only links after it, so they hold every
   account as it was. Plant choices made in the new tables since the switch are not carried
   back. Tried on the local database (state test Z10).
7. Frontend: push `main` (Cloudflare builds it). Every account, plan, plant-choice and
   billing screen reads `api_account_state` and the text catalog
   (`supabase/functions/_shared/text.ts`, built into `public/build/text.js`). It must not
   ship before step 6: before the switch the new tables are not the record.
   From here the switch is not undone. Start the new delete job:
   `supabase db query --linked "select billing.start_delete_job()"` (schedules `billing-delete`,
   every 5 minutes, `billing.delete_due()`). Until now nothing was deleted on a schedule.
8. After the new frontend is live and 24 to 48 hours of polls, payments and emails look right
   (`billing.alerts()` empty, no new `billing_command_failed` in PostHog):
   `supabase db push --linked` for `0252_billing_drop_old.sql` (written as 0260 in
   `supabase/after-switch-over`; pushed 2026-11-24, SOLAR-655). It refuses to run before
   `billing.switch_on()`. It drops `plant_picks`, the `held` flag, `plant_users.paused`, the
   old billing tables (`private.billing`, `billing_charges`, `free_week_logins`,
   `offer_members`, `offers`, `plant_week`), every function they feed, the old billing cron
   jobs, the one-off copy, the switch-over pause and the way back (`switch_off`), and skips old
   billing emails still queued.
   It keeps `api_offer`, now read from the billing tables, so the website keeps its prices. It
   checks that nothing left reads or calls them, or it stops.

## History engine (SOLAR-686, 0285; SOLAR-693, 0291)

Every past-day fetch is schema `history` and the `history` edge function (released 2026-11-28,
v0.67.0). 0291 drops what the two old engines left: the `plant_config` bookmark columns,
`billing.history_fetches`, `billing.history_lanes`, `private.refill_queue`,
`private.recover_kicks`. There is no way back past 0291; restore from the backup taken before it.

A project still before 0285 (a new staging project, say) needs 0285's pre-step first: 0285
refuses to run while the old engines run. Back up `public.plant_config`, `billing.history_fetches`,
`billing.history_lanes`, `private.refill_queue`, `private.recover_kicks`, `public.app_config`; then
`select cron.unschedule(jobname) from cron.job where jobname in ('recover', 'billing-history',
'first-load-continue', 'plant-energy')`, wait 3 minutes, then push 0285 alone
(`supabase db push --remote` with only migrations up to 0285 in place, or a release from the
commit before 0291). Ask History for any link that ran across: `select history.start(plant_id,
null, 'link') from public.plant_config where backfill_next is not null`. Then release 0291.

0291 makes the plants.settings view again in the quiet part of a minute (45-52 s past), so the
release may wait up to a minute there.

At the 0291 release, after `npm run release`, delete the two old edge functions:
`supabase functions delete recover --project-ref <ref>` and the same for `sync-plant-energy`.
Nothing calls them since 0285.

Check after a release: `select status, count(*) from history.days group by 1`; the `history`
heartbeat in `billing.job_heartbeats` moves each minute; `job-check` shows `history-queue` not
failing.

## Changing the domain

Two places know the origin:

- **Browser → link (CORS).** `DEFAULT_ORIGINS` in `_shared/cors.ts` lists
  app.princesolarhub.com only (SOLAR-116); princesolarhub.com no longer runs the app. A change needs
  `supabase functions deploy link`. Another origin can be added without a code
  change: `supabase secrets set LINK_ALLOWED_ORIGINS=https://app.example.com`.
- **Supabase Auth.** Dashboard → Authentication → URL Configuration: Site URL and
  the redirect list must include the new origin, or confirmation and reset links land on the old one.

- **www.** A Cloudflare Redirect Rule ("www to princesolarhub.com (SOLAR-113)", Rules →
  Redirect Rules) sends `https://www.princesolarhub.com/*` to `https://princesolarhub.com/${1}`
  with a 301, keeping the query. Sign-in is stored per site, so without it a www visit
  looked signed out. The www DNS record must stay proxied for the rule to run.
- **Showcase at the apex.** One Pages project answers on both princesolarhub.com and
  app.princesolarhub.com. A Cloudflare URL rewrite ("apex / shows showcase (SOLAR-116)",
  Rules → Transform Rules → URL Rewrite) serves `/welcome` when the host is
  princesolarhub.com and the path is `/`, so visitors and search engines land on the
  showcase; its sign-in links go to app.princesolarhub.com.

The cron jobs (0009, 0030) POST to `https://<project-ref>.functions.supabase.co`, which
does not change with the site's domain.

## Layout

| Path | What |
|---|---|
| `public/` | the whole frontend, published as-is |
| `public/config.js` | version + per-environment Supabase URL/key |
| `supabase/migrations/` | schema and RPCs |
| `supabase/functions/` | `poll`, `history` (every past day, SOLAR-686), `link`, ... |
| `supabase/functions/_shared/` | code bundled into every function that imports it; a change here needs those functions redeployed |
| `.github/workflows/secrets-guard.yml` + `.gitleaks.toml` | fails if a secret is anywhere in the repo or its history |

Project ref `pmakzojwhouamawgszrc` · app https://app.princesolarhub.com, showcase https://princesolarhub.com, on Cloudflare Pages (SOLAR-86, SOLAR-116) · GitHub Pages switched off (SOLAR-110)

## A refund held by a dispute with no final notice (SOLAR-766)

The refund waits and the `refund_held` check stays open (mailed once) until the dispute's end is
known. It never ends on its own. If Paystack's notice never comes, look the dispute up in the Paystack
dashboard and record how it ended, under its own id (`lost` true only when the bank took the money;
amount in cents):

```sql
select billing.record_dispute('<payment reference>', 'charge.dispute.resolve', 'won', false, null, now(), '<dispute id>');
select billing.record_dispute('<payment reference>', 'charge.dispute.resolve', 'lost', true, <amount>, now(), '<dispute id>');
```

Won: the next daily run sends the refund. Lost: it sends the rest, or closes it.
