# Deploying

Production ships only through `npm run release` (`scripts/release.mjs`, SOLAR-679 F2, F3), run
from Brynne's Mac on his say-so. Decided 2026-11-26: he is the only developer, so no production
key lives in GitHub; GitHub runs the tests only. Revisit when more developers join. The script
takes one commit through four stages and stops at the first failure:

1. **Checks**: on `main`, clean tree, HEAD equals `origin/main`, and every GitHub check for that
   commit green (node, deno, sql, staging).
2. **Database**: the `functions_url` Vault secret if missing; every live function compared with
   its file, except those the pending migrations change; `supabase db push`.
3. **Functions**: `supabase functions deploy` (unchanged ones are skipped), then every live
   database function compared with its file (`node scripts/db-files.mjs --live`).
4. **Frontend**: built from a clean copy of the commit with content-named files and source
   maps; the maps go to PostHog and are deleted; `wrangler pages deploy`; then the live
   `config.js` must show the version and every `/build/*.js.map` must answer 404 (F19).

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
`supabase db dump --remote=<ref> --data-only -s <schemas of those tables> -x <reading tables, comma separated> -f ~/Backups/prince-solar/<date>-pre-<nnnn>/data.sql`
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
recovers (SOLAR-758, 0330). Better Stack (free plan, email to admin@) is the dead-man signal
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

Until the Paystack account is verified, production runs on the test key: only the
accounts in `PAYSTACK_TEST_USERS` can pay (Paystack test cards), everyone else gets
"Paid plans open soon" (SOLAR-267). When the live key arrives, in this order:

1. Remove the tester's test billing and every fake SunSynk login (`name@mock`, SOLAR-270)
   with its fake plants (the tester's real plants and readings stay):
   `supabase db query --linked -f scripts/sql/go-live-tester-cleanup.sql`
2. `supabase secrets set PAYSTACK_SECRET_KEY=<live key>` (paste it yourself).
3. `supabase secrets unset PAYSTACK_TEST_USERS`
4. Paystack dashboard, live mode → Settings → API Keys & Webhooks: webhook URL
   `https://pmakzojwhouamawgszrc.supabase.co/functions/v1/billing/webhook`. Test and live
   modes keep separate URLs; without it refunds and disputes never arrive.

Fake SunSynk logins came back for testers on 2026-11-10 (SOLAR-477). Each function that
calls SunSynk answers a `name@mock` login itself (`_shared/mock-fetch.mts`, SOLAR-637; the
`mock-sunsynk` function was deleted in SOLAR-669), and only user ids in the `TESTER_USERS` secret may link `name@mock`
(`scripts/set-test-users.sh` sets it; today the +test account), or whose confirmed email
matches the `TESTER_EMAIL_PATTERN` secret (a regular expression; today every
brynneprince98+testN@gmail.com). Email sign-up must stay confirm-first, or anyone could
claim a matching address. Everyone else gets
"SunSynk rejected those credentials". Billing ignores the list: testers pay on the live
key. To switch it off: `supabase secrets unset TESTER_USERS TESTER_EMAIL_PATTERN`, then
the fake-login part of `go-live-tester-cleanup.sql`.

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
