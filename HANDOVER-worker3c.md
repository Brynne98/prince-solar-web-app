# Handover, worker 3 to 3c (6 Dec 2026, ~04:50 SAST)

Control: control 5, thread mcp:15660d41-6df6-4d6b-b9e5-cecbc1978913. Every report, question, release-pair ask and owner
wording goes there. Never ask Brynne. Reviews: Sol only. Never touch plants 538820 / 495944 or their logins. No AI credit.
Previous note (worker 3): HANDOVER-worker3.md beside this file (untracked). Its sections 1, 2 and 4 are done.

Worktree: /Users/brynneprince/.t3/worktrees/prince-solar-web-app/t3-003a0d74-f10315cc5fce8f6e
Branch: t3/solar-824-owed-once (off origin/main ed0bd224).
Not committed on purpose: `supabase/config.toml` points at my local stack (project_id w3-launch, ports 5862x).
Before the release merge: `git checkout supabase/config.toml`, and `git rm HANDOVER-worker3c.md` (this file is committed on
the branch only so it survives; it must not ship). A copy of the local config is in my scratchpad as config.toml.w3, which
goes with my session; to rebuild it set project_id = "w3-launch" and ports 58620-58629 in config.toml.

## Done this session

- v0.78.34 live 02:07 SAST (25a2dfe1): SOLAR-750 clean-up script (stays In Progress until the launch-day real run),
  SOLAR-756, SOLAR-814 wording (Done). Slip: first push 04d0558d had no version bump; fixed a minute later, before release.
- SOLAR-768 Google sign-up test checked; link cancelled, app account deleted, Brynne's account untouched. Done.
- SOLAR-372 steps 4-7 local, comments on the ticket. Stress exit 0; races offer 9 + refund 8 runs, 0 failed (control: enough);
  56 billing-state shots; step 6 quotes day 0 R441 / day 10 R456.81 / last day R490; step 7 = S762/S763 in test:state.

## 1. v0.78.46, no migration: waiting for control 5's go (queued after 823)

Commits on the branch:
- 862fceba SOLAR-824: Billing shows "took back" once; card body = "Readings have stopped." + history line
  (text.ts payScreen(s, owedApart), tabs.jsx passes !!note). Ticket In Progress.
- e5bf5f31 SOLAR-825: past-due button "Pay" when no card saved, "Pay with another card" with one. WAITING ON BRYNNE.
  If no: `git revert e5bf5f31` (no history rewrite). Ticket in Backlog; move to In Progress on a yes.
- db63e54c SOLAR-826: Pay yearly with nothing off says "A year from today." Ticket In Progress.
- this handover file (remove before release).
Checks (after db63e54c): billing-screen-test 75/75 (new checks for all three); npm test 0; test:deno 211 passed;
test:state on a clean local DB 0 failed (1,682 billing checks); mock e2e 136/136. Shots after the fix:
scratchpad shots/824-after-390-light.png, 825-after-390-light.png (session scratchpad, may be gone).
Release: merge origin/main, rerun npm test + test:deno, `date` (not :25-:35, :55-:05, 23:55-00:20), ssh -T says Brynne98,
BUMP the version in public/config.js AND supabase/functions/_shared/errors.ts to v0.78.46 in a "v0.78.46: ..." commit,
`git push origin HEAD:main`, wait for GitHub checks green, then `npm run release` from a clean clone
(git clone git@github.com:Brynne98/prince-solar-web-app.git in a scratchpad; npm ci; git pull --ff-only). Report live at once.
Then comments on 824/826 (and 825), move them to Done.

## 2. SOLAR-751 restore test, 12:00 SAST today

Click steps already sent to control 5 (Brynne does them): Backups → Restore to a New Project → newest backup; name
prince-solar-restore-test; price over $1 stop; create, send "started" + ref; Data API off; delete only on our word.
Freeze: no release from 11:55 until the clone is deleted (told control). Never 03:30-06:30 UTC.
Before 12:00, read only: `supabase backups list --remote=pmakzojwhouamawgszrc` (CLI v3, run from the main repo folder)
and `select * from private.jobs_lease` on production.
After "started": DEPLOY.md "Restore test" steps 2-4: the stop loop with `supabase db query --remote=<CLONE> --yes`
(NEVER production's ref), time A, pass bar (migration, db-files --live with SUPABASE_PROJECT_REF=<CLONE>, newest reading,
row counts vs production counts at that time, partitions, unvalidated FKs, one Vault row decrypts true), time B,
pg_database_size. Then read production's job-check. Then Brynne deletes; check `supabase projects list`. Proof on SOLAR-751.

## 3. SOLAR-748 and SOLAR-658 prep (not started)

- 748: "Privacy, PAIA and terms pages: fix contradictions and missing company details" (In Progress). Read the ticket;
  owner-visible words go to control first. Memory legal-launch-decisions applies.
- 658: Infobip switch is LATER, not at launch (DEPLOY.md step 6). Ask control what "prep" means before any change.

## 4. SOLAR-372 left

Step 3 (real Paystack TEST key, card pages paid by hand) not run. Section 2 (real money) and launch-day rows are
control's/Brynne's. Last-day quote wording found in step 6 became SOLAR-826.

## 5. Local stack and clean-up (all mine; remove when the work is done)

- Local Supabase stack w3-launch (ports 58621 API, 58622 DB). DB holds mock e2e accounts (e2e-m8bdhp-*) and my shot seeds;
  test:state needs a clean `supabase db reset --local` first (leftovers fill launch places: 5 false fails).
- Servers from scripts/billing-e2e/run.sh (pids in .e2e-tmp/*.pid) and serve-app on :3023 (.e2e-tmp/serve.pid).
  Stop: `scripts/billing-e2e/run.sh <key file> stop` (key file first), `kill $(cat .e2e-tmp/serve.pid)`,
  `supabase stop --project-id w3-launch`, `rm -rf .e2e-tmp`.
- Release clone in my session scratchpad (release/); goes with the session.
- Preview tabs: all closed.
