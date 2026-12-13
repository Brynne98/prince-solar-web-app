# SOLAR-372 handover, w66 to w68 (13 Dec 2026)

Brief from control 32: full end-to-end test for SOLAR-678. A = production, no payment. B = billing in depth on a
local stack with the Paystack test key. Done when every step has pass/fail with a screenshot, a pass/fail table is
on SOLAR-372, and each bug has its own ticket (labels Bug + Before launch). SOLAR-372 is In Progress.

Draft table: `reports/solar-372-results.md` (this branch). Fill in what's left, then post it to SOLAR-372 as a comment.

## Done

- A: magic-link sign-in, sign-in screens, 12 pages x 390/1280 x light/dark on +test2 (clean), ended-plan
  account +test (clean), link and remove a @mock login, bell list, billing up to the pay confirm (Cancel pressed),
  emails in Gmail up to 7 Dec.
- B: functional-mock 136/136 (twice), functional-real 13/13 with Paystack test cards, billing-state-test
  1,732/0 on a clean database, billing screens for 9 states at 4 sizes (clean), wrong password on local.
- SOLAR-967 (switch read on while emails off): fixed, released in v0.78.177, Done.
- SOLAR-968 (new plant reads Paused then Offline): filed, now with w67.

## Left

1. Done: tonight's away@mock emails arrived (see "Email check").
2. A: alert emails other than No readings / Readings back were seen only in Gmail history; no fresh grid/battery/
   panels alert was triggered. Decide with control whether that needs a fake plant that drops grid, or counts as covered by
   the B1 suite emails E1-E6 plus Gmail history.
3. A: the production sign-in with a wrong password can't be scripted (the bot check stops it). If control wants it,
   Brynne types it once in the pane; otherwise the local pass stands.
4. Screens: the contact sheets sit on local branch `solar-372-report` under `reports/solar-372-shots/`
   (commit 688edf99). **Never push them**: they show the test email address and the repo is public. Plane only
   uploads from a public URL, so the SOLAR-372 comment names the sheets and where they are; or send them to control
   with t3_thread_send_attachments.
5. Post the table to SOLAR-372, report to control, then clean up (list below).

## Reviews

- Sol + Neon only. Don't use Qwen (local model) while Brynne's local-models chat is running, until control says otherwise
  (Brynne via control 32, 13 Dec). The SOLAR-967 Qwen review had already finished; none is running.

## How things were run

- Production reads: `supabase db query --remote=pmakzojwhouamawgszrc --read-only "<sql>"`. Mail queue: `msg.outbox`
  (status, drop_reason); prefs: `public.email_prefs`, `public.push_prefs` (missing row = all on).
- Production sign-in as a tester: admin `generate_link` (magic link) with the secret key, follow the link, put the session
  in localStorage `synsynk.auth`; or open the link in the incognito pane. See memory "Live tester sign-in".
  Use the publishable key from `public/config.js` for production, not the local one.
- Headless shots: playwright-core at `~/.npm/_npx/e058441c325e062a/node_modules/playwright-core/index.mjs` with
  the installed Chrome. A full desktop page needs a tall viewport (main pane scrolls), e.g. 1280x2200.
- Local stack: `supabase/config.toml` was edited locally (project_id solar-372, ports 514xx) to avoid another
  worktree's ports, then restored. Never commit that edit.
- Billing suites: `scripts/billing-e2e/run.sh <keyfile>` (test key from `.env`). Another worktree held 4610/8710,
  so w66 used a copy with 4611/4701/8711. `serve-app.mjs` on :3023 signs any e2e user in via `/e2e-signin?email=`.
- billing-state-test fails 6 checks on a database the e2e suites have dirtied; `supabase db reset --local` first.
- Paystack test checkout in the pane: `span.card__number:text-is("Success")` / `"Declined"`, or
  `text=Bank Authentication` then `Authenticate`; then `button:has-text("Pay ZAR")`.

## Clean up

- Done by w66: local servers stopped by saved PID, `supabase stop` (solar-372), config.toml restored, release
  clone removed, secret files deleted (production secret key, test key file, sessions), beach@mock removed from +test2,
  +test2 signed out, pane tabs closed.
- Left for w68: scratch folder
  `/private/tmp/claude-501/-Users-brynneprince--t3-worktrees-prince-solar-web-app-t3-solar-372-e2e-a6d7954d7147eb78/59c2776d-89b4-4334-8741-0990b2f0a2d7/scratchpad`
  (scripts, logs, shots; no secrets). Branch `solar-372-report` once
  the sheets are no longer needed (`git branch -d` won't work since it's not merged; ask control).
- +test2 prefs: email and push "readings" are both on now (were email off, no push row). Leave as is.
- Leave the other worktree's servers (4610, 8710, 3027) alone.

## Email check

Pass, 13 Dec. First "No readings" emails to +test2 since 7 Dec, now that its readings switch is on again:
- 23:16 SAST "No readings from Away home" (last reading 22:14), email sent and in Gmail.
- 23:25 SAST "Readings back at Away home" (1h 11m gap), email sent and in Gmail.
- Push rows dropped as "no device" / "down had no pop-up": expected, +test2 has no browser pop-ups on.
So item 1 of "Left" is done.
