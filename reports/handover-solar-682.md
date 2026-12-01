# Handover: SOLAR-682, rework step 4 (messages)

29 Nov 2026. For the fresh worker who builds Brynne's answers 1A, 2B, 3A.

## Role and where things are

- You are the implementation worker for SOLAR-682 (Plane project Prince Solar,
  id 5396538e-2e09-4a5d-ac7c-db277a565664). Report to the control thread
  `mcp:23f92036-efb2-490a-a957-d4b619f5c10f` with `t3_thread_send`: the rules page changes,
  when merged, when released.
- Branch `t3/rework-step-4-messages`, merged to main at `3d62f3f6` and pushed. Not released.
- Rules page: `reports/rework-step-4-messages.md`. Signed by Brynne 29 Nov: 1A, 2B, 3A. Q4
  (keep Resend, not Infobip): yes. Write the signature and the chosen answers into the page.
- Ticket comment of 29 Nov 18:35 on SOLAR-682 has the full proof of what is merged.

## What is merged (step 4 so far)

- **One queue.** `billing.outbox`, `outbox_take`, `outbox_done` and notify's billing pass are gone.
  `billing.outbox_put` writes `public.email_queue`; `msg.outbox` sends. Billing keeps its holds and
  send-time check (`billing.mail_check`, called by `msg.email_guard`) and its facts
  (`billing.mail_facts`, merged in `msg_email_take`). Migration
  `supabase/migrations/0294_messages_one_queue.sql`, one transaction, locks `billing.outbox`,
  moves every row, binds rows already tried to `ob-<old id>`, drops the table.
- **One email sender.** `_shared/outbox.ts` (`sendEmail`, `EMAIL_URL`, `EMAIL_READY`), Resend in
  `_shared/resend.ts`. A row sent alone binds `ms-<id>` first; a row bound to a non-`mb-` key goes
  alone under it; a refused batch's rows are rebound to their own key (`msg_email_bind` p_from).
- **A6, one outage, one message.** `private.readings_said_elsewhere` (plants.now reason in
  plant_gone, login_refused, reconnected, brand_down, our_side) stops "readings stopped" in
  `email_sweep` and again in both guards. `msg.folded` drops a "readings back" after a
  relinked / share_back / brand back (data.brand, matched with `plants.brand_of`) for the same gap,
  and returns 'wait' while one is still queued.
- **Error emails (E1-E7).** `errors.ts` counts every note (`error_notes_add`) before the hourly
  PostHog cap; `error_mail_take` decides (3 in an hour or a crash, 10-minute burst, 24 h quiet per
  error, 07:00 summary on `plants.market_tz()`); `error-alert` sends directly on cron job
  `error-mail`; a 400/422 clears the pending email; other failures retry under the same key.
  PostHog's webhook still calls `error-alert`, which now only counts web-app issues (ref = event id).
- Email counts for kinds no longer sent (winback, bill_free, unpaid_*) removed from `trackSent`.

## Build next: Brynne's answers

The page's questions, as put to Brynne. The control thread holds her exact options; check there
what A and B meant for each before building, and write it into the page.

1. **1A**: "reconnected" goes once the first plant on that login reads again, naming both
   ("Reconnected. Readings are back since 21:34"). A login with no plant sends it at once.
   Touches `private.email_on_relink` (today it queues `relinked` at the login's ok), the wording in
   `_shared/text.ts` (alertMail / loginEvent `relinked`), and the fold (`msg.folded` may then be
   simpler). Keep "since" from the last good reading (`plants.last_death`, R28, 0286).
2. **2B**: quiet hours, the non-recommended option (recommended was "none"). Confirm the hours and
   which channels with the control thread before building; it is not on the page.
3. **3A**: pop-ups for shared-plant stop/back: add `share_down`, `share_back` push rows to
   `msg.kinds`, `private.is_alert`, the push switch (same as "Reconnect your login"), the popup words
   in `_shared/text.ts`. Journey test K2 in `scripts/sql/messages-journey-tests.sql` asserts they
   are email only: update it.

## Also left for step 4

- Rename the brand-named kinds and switch (`sunsynk_down`, `sunsynk_back`, the `sunsynk` email
  switch) and the words in `_shared/text.ts`, `email.ts`, `notify/index.ts` to the brand's name
  from `plants.brands.display_name` (SOLAR-681 comment on SOLAR-682). Counts in
  `scripts/known-vendor-strings.json`. Brand-back rows already carry `data.brand`.

## Left on purpose (reviews by Sol and Neon, then a Sol re-check)

1. Billing mail retries until it expires (7 days, or its own end date), not 5 tries.
2. Per-device pop-up retries (`msg_push_take`) skip the send check, so a queued "readings stopped"
   pop-up already tried can still go after the reason turns.
3. An open error burst looks back an hour from its start, so it can take in another error whose
   three notes span up to 70 minutes.
4. A PostHog webhook replay with no event id counts twice.

## Release steps (only after the control thread's word)

1. The control thread says the v0.68.0 24 h reader check passed, and Brynne has signed the page.
2. Backup (DEPLOY.md rule): 0294 rewrites `billing.outbox` into `email_queue` and drops it, so dump
   `billing.*`, `auth.users`, `public.plant_config`, `plants.plants`, `plants.logins`,
   `plants.login_plants` to `~/Backups/prince-solar/<date>-pre-0294/data.sql`.
3. From the clean release clone only:
   `/private/tmp/claude-501/-Users-brynneprince--t3-worktrees-prince-solar-web-app-solar-681-logins-plants-3d50509384480e3c/29a49c03-55d6-4b7f-9fe6-e6156703fb2b/scratchpad/release`:
   `git pull --ff-only origin main`, then `npm run release`. Never from
   ~/Projects/Personal/prince-solar-web-app.
4. 0294 runs `private.schedule_jobs()`, which adds cron job `error-mail` (calls `error-alert` each
   minute). Check it exists after: `select jobname from cron.job where jobname = 'error-mail'`.
   `error-alert` needs NOTIFY_LIVE=1 (already set for notify) to send.
5. PostHog's error destination to `error-alert` stays on.
6. After: `api_health` as in DEPLOY.md; one notify-email run with no `msg_email_pass_failed`.

## Proof to repeat after each change

- Own local stack, not another worker's: copy `supabase/` to a scratch folder, give
  `config.toml` its own `project_id` and ports (577xx were used), `supabase start`.
- `STATE_DB_URL=... npm run test:state`, `npm test`, `npm run test:deno`: exit 0.
- `node load-test/v3/hold-check.mjs <api> <service key> <db>` when a cron job changes: 500-plant
  fleet from `load-test/v3/load.ts 500`, 150 history days queued, fake SunSynk
  `node load-test/v3/sunsynk.mjs 500 4400`, `supabase functions serve` with
  `scripts/mock-sunsynk/mock.env`. Clear with `lt3.clear()` after.
- Migration: built by a generator from the function files (cat each changed file in order, DDL in
  between); keep 0294 the one migration for step 4 until it is released, or start 0295 if main
  has taken it. Pull before merging; another worker may hold the next number.
- `scripts/email-preview.mts` is broken on main (copies email.ts away from text.ts); run a copy
  under Deno that imports email.ts in place.

## Rules

- Plants 538820 and 495944 and their logins are read-only on production.
- No real email or push from tests; local stack's capture only. No hand patches on production.
- No AI attribution anywhere. Never print secrets.
- Alert emails inform only: no guessed causes, name the exact thing, never repeat what the page shows.
- "Uses the grid" off means no grid emails.
- Same fix fails twice: stop and report.
- Code should shrink: step 4 so far is +497 / -326 outside tests, generated files and migrations.
