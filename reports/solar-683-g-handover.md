# SOLAR-683 g: lost dispute rebuild, B16, SOLAR-718, SOLAR-719 (handover)

- Code: branch `t3/solar-683-lost-dispute`, local only (no push, by the control thread's say),
  worktree `/Users/brynneprince/.t3/worktrees/prince-solar-web-app/t3-25c1d944-9596a8cc5244ee68`.
  Final code head **ef48fc45** (the e2e rerun runs on it); the commit after it adds only this
  brief's last lines. Contains origin/main up to d734cbb5 (v0.72.1). Migration
  `0301_lost_dispute_unpaid.sql`.
- Rules text: branch `t3/solar-683-rules-b18`, local only, worktree
  `/private/tmp/claude-501/-Users-brynneprince--t3-worktrees-prince-solar-web-app-t3-25c1d944-9596a8cc5244ee68/d8c045f0-c92b-4750-b9fd-9691df3e8073/scratchpad/rules`
  (scratchpad: copy it out or push it before a reboot), commit a8dc1270 off
  origin/t3/solar-683-rules-draft: B18 follows the 11 Nov decision.
- Lines, whole branch against origin/main (no tests, migrations, reports or generated files):
  +293 -131. Billing simulator deleted: -4,429. Migration 0301: +1,563 (function bodies in full).

## What it does
- B19 (Q3): a lost dispute or reversal on any bill is a bill of its own (`invoices.kind = 'owed'`,
  one per dispute id). A running plan goes past due; the job charges owed bills first, then the
  renewal. Unpaid, the plan ends on day 15; the owed bill stays open and payable (pay now, card
  page). No new plan, renewal payment or delete while owed. The disputed card is switched off.
  Owed bills have every renewal protection (hold, revive, 24 h page end, emails, receipt, label).
  A renewal paid while owed is refunded (`owed_first`) and charged again after. `amount_owed_minor`
  dropped (0 rows in production on 30 Nov).
- B16 (rules: Changed): a saved-card charge pending over 24 h stays open, holds new charges on
  the account, alerts `attempt_pending`; day 15 still ends the plan; a late success made before
  the end brings it back.
- SOLAR-718: Payment history says how much came back ("R20 refunded"); refunded payments stay
  listed (11 Nov, SOLAR-489).
- SOLAR-719: daily run charges 30 at a time (helpers.ts).
- billing-sim deleted; its gate test is `scripts/gate-test.mjs` in `npm test`.

## Proof (fresh local db from every migration)
billing-state-test 1110 checks 0 failed; db-files, msg-state, billing-lock, lock-order,
history-delete-run, history-race, plants-state, cron-gate exit 0; npm test exit 0; test:deno 130
passed. Each LG/B16/RF test failed on the code before its fix.

## Reviews
Sol x5 rounds, code review high, security review (no findings). Left on purpose: a charge already
sent when a dispute lands (seconds-wide race); a renewal page opened before the loss and paid after
the debt is cleared is kept (both bills paid); dispute query cost under the account lock (rare);
the billing-run 150 s worst case (pre-existing, not changed by 30 at a time).

## Left to do
1. Control thread's go: the e2e thread reruns `scripts/billing-e2e/run.sh` (branch
   t3/billing-e2e-suite) on the final head; any bug it files is fixed first.
2. Bump to v0.73.0 (public/config.js and supabase/functions/_shared/errors.ts), commit, merge to
   main, `git push origin HEAD:main` after `ssh -T git@github.com` says Brynne98.
3. Release from the clean clone only, after its checks are green:
   `/private/tmp/claude-501/-Users-brynneprince--t3-worktrees-prince-solar-web-app-solar-681-logins-plants-3d50509384480e3c/29a49c03-55d6-4b7f-9fe6-e6156703fb2b/scratchpad/release`
   (`git pull --ff-only origin main`, `npm run release`). 0301 drops a column: take a dump of
   billing.invoices to ~/Backups/prince-solar/ first.
4. 1 h read-only live check: 0301 applied, `select count(*) from billing.invoices where kind='owed'`,
   no new errors, billing alerts, outbox clean, billing heartbeat. Never touch plants 538820 /
   495944 or logins d0adadfe, ac230374, 8b2d208c.
5. Draft B18 text: commit a8dc1270 on local branch t3/solar-683-rules-b18 (off
   origin/t3/solar-683-rules-draft), not pushed.
6. Report to the control thread; Plane: SOLAR-683 comment with proof, SOLAR-718/719 to Done.
