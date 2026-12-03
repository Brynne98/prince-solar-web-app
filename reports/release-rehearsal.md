# Release rehearsal (SOLAR-372 step 1)

Run 2-3 Dec 2026, local only, on c3e8a68c (v0.76.12, migrations to 0323). Branch t3/release-rehearsal. Nothing pushed, merged to main, deployed or read on production. Source branches not changed.

## Result

| # | Merge commits | Migrations | npm test / test:state / test:deno |
|---|---|---|---|
| main | c3e8a68c | to 0323 | 0 / 0 / 0 |
| 1 | b62ef589 (745), 98d27252 (744) | 0324 | 0 / 0 / 0 |
| 2 | 2a1fbe9d (754) | 0325 | 0 / 0 / 0 |
| 3 | 7aa1dad4 (747, 753, 746) | 0326-0328 | first 1 (conflict 2 below), then 0 / 0 / 0 |
| 4 | 19d5cc5f (749), ec417b3c (748) | 0329 (was 0326) | 0 / 0 / 0 after each |
| 5 | 5ad264a0 (755, 758, 759, 761-766) | 0330-0336 (were 0329-0335), 0337 | 0 / 0 / 0 |
| 6 | a32c80d8 (750, 756, 757) | 0338 (was 0328) | 0 / 0 / 0 |
| 7 | acea551b (751, 760) | 0339 (was 0336) | 0 / 0 / 0 |
| after review | f4ac2475 | none | 0 / 0 / 0, again 0 / 0 / 0 at 00:29 SAST |

Each on a database built from every migration. Run between 22:55 and 00:30 SAST, so not at 02:00 and 11:30 as the plan's step 2 asks.

More runs:

| Run | Result |
|---|---|
| Billing mock after 5 | exit 0, 118 of 118 |
| Billing mock after 7 | exit 0, 118 of 118 |
| Billing stress 500 and 5,000 after 5 | exit 0, 17 pass, 0 fail, cap 40 of 40, 0 double charges |
| Billing stress 500 and 5,000 after 7 | exit 0, 17 pass, 0 fail |
| main's billing function on the 0339 database | 93 of 96: the 3 are the booked monthly-to-yearly switch, refused (409) |
| figures-same, 3 against 2 | exit 0, 1,755 lines, same |
| figures-same, 4 against 2 | exit 0, 1,754 lines, same |
| 500 plants over midnight, saves beside | main: worst minute 3,438 ms; 0339: 1,477 ms (bar 3,500). Saves' worst minute 745 and 910 ms |
| Staging on 7 (real functions, cron) | staging-check, tenancy-check, settings-check exit 0; the lease was renewed by the functions |
| jobs-off-test, each of the 6 holds taken out in turn | exit 1 each time |

## Conflicts solved

1. package.json: test lists joined, nothing lost. Steps 4, 5 and 6. jobs-off-test added in 7.
2. 754's test calls plants.now_figures in a form 747 drops. It now reads the same trend from plants.now_save's answer (the app's path).
3. terms.html: 761's monthly-to-yearly line and 748's lines, plus the approved wording.
4. 0339 rewrites billing.delete_due, private.history_delete_run and public.job_check_inputs whole. Its bodies now hold 749's and 758's rules too. The other 6 functions in it are as on the branch. Every line each branch added to a shared file was compared with the result: only migration numbers and the lines named here differ.
5. 757's nightly error-report delete was not held on a restored copy. 0339 holds it, as it does the others.
6. supabase/rollback/0305: 757's job added. DEPLOY.md: 757's job in the hold list and the turn-on list.
7. scripts/jobs-off-test.mjs is new: 760's holds had no test in the suites.
8. figures-same.sql called private.plant_readings_delete, which 749 drops. It deletes the rows itself now. Found after step 7, fixed in f4ac2475; on a real release the fix belongs with release 4.

## Faults found on branches

| Branch | Fault | State |
|---|---|---|
| refund-claims-alerts (765) | Old billing function on the new database could send a part refund whole, or one already sent again | Fixed on this branch (3 Dec, below) |
| refund-claims-alerts (766) | In those minutes the old billing function sent a refund at once, with no dispute hold | Fixed by the same change: held |
| refund-claims-alerts (761) | Old page, new backend: monthly to yearly on the same plan is refused until the page reloads | Not fixed, minutes |
| document-rollback (751) with 766 | Restore runbook: dispute put back before the refund_due line loses the dispute hold | Fixed in f4ac2475 |
| document-rollback (760) | JOBS_OFF does nothing until the new functions are deployed. During that gap old job-check renews the lease | No restore during the release |
| document-rollback (760) | "Deletes nothing" was too strong: old rows of the delete log and cron's log still go | Wording fixed |
| solar-launch-retention (757) | Its delete job not held on a restored copy | Fixed in 0339 |
| solar-747 | figures-same.mjs uses the real clock: run it clear of midnight and of 00:15. It also can't compare across release 6 (it drops a trigger's function). Near 23:56 and 00:15 it gave false differences | Not fixed |
| purge-unkept (749) | History part of DEPLOY.md (billing switch-over) names the dropped purge function | Left: history only |
| solar-748 | Named Infobip as sending sign-up mail | Fixed: Resend alone (privacy and PAIA pages; terms never named it; English only). reports/solar-658-infobip-pages.patch is not on the branch, so it has to be written again for SOLAR-658. reuse-check fails while a page names Infobip: drop that rule then |

## Migration time and locks

Main's schema (0323) with 500 plants (2.8 M minute rows, 2.7 M readings), 5,000 accounts with bills, attempts and refunds, 50,000 account events. 8 save sessions and 2 job sessions ran throughout (143,677 saves, 3,991 job calls), as plants.now_save and the jobs; the poller's whole save (poll_commit_v2) was not driven. lock_timeout 4 s. Billing stress ran beside it on another database.
Not through the CLI: each file in one psql transaction.
**0 errors, 0 sessions waiting on a lock, slowest save 34 ms.** Waits on the plants' own advisory locks are not counted.

| Migration | ms | Locks on tables |
|---|---|---|
| 0324, 0325, 0326, 0327, 0328 | 33, 28, 31, 30, 47 | none |
| 0329 | 46 | account_events: no writes while its index is built; private.plant_purge dropped |
| 0330-0334 | 31, 35, 39, 39, 33 | none |
| 0335 | 58 | billing.refunds exclusive; rewrites tries on refunds not yet sent |
| 0336 | 35 | none |
| 0337 | 65 | billing.refunds exclusive (2 columns, check, index) |
| 0338 | 35 | plants.logins: no writes while the trigger is made |
| 0339 | 42 | its own new table |

A first run was thrown out: the harness called the delete job, which emptied the made-up plants.
Local, so the Mac's disk and this data. Live times differ.

## Releases

Every release: bump both versions, `npm run release` (backend first, page second). 5 is best outside 05:45-08:15 SAST (renewals), no longer for refunds. A function rollback = deploy the older commit (DEPLOY.md, Rolling back).

### 1 (SOLAR-745, 744)
- Ships: "ever had a reading" read from its own index. A test fix. Owner sees nothing.
- Order: backend only. Functions: none. Old and new page both fine.
- Migration: 33 ms. Dump: no.
- Check in 10 min (read): newest readings under 5 min old; job-check clean; plant-now run time down.
- Roll back: new migration with the old plants.now_build and billing.has_history bodies; plants.has_reading can stay.

### 2 (SOLAR-754)
- Ships: Saved's % from kWh; the rand amount unchanged.
- Order: backend, then page. Functions: notify, error-alert, job-check, billing use _shared/email.ts; let release deploy all.
- Old page + new backend: fine (it shows no Saved badge when both rands match). New page + old backend: fine. Old report email on new database: hides Saved's % when both rands match, until deployed.
- Migration: 28 ms. Dump: no.
- Check: a no-grid plant's Home and Saved % equal (5 minutes after); no NaN.
- Roll back: old figure_trends body in a new migration; page rollback.

### 3 (SOLAR-747, 753, 746)
- Ships: minute build cheaper, same figures. At midnight a sending plant shows 0.0 kWh and R0, Independence a dash.
- Order: backend, then page. Functions: none change.
- Old page + new backend: same figures. New page + old backend: the new page uses nothing new from the server.
- Migration: 0326 31, 0327 30, 0328 47 ms. now_build, now_figures, period_figures dropped and made again in 0328; saves in flight had no error. Dump: no.
- Check: plant-now run time, worst under 3.5 s; saves with no timeout; a card equals the same figure before. Midnight itself must be watched at 23:55-00:15.
- Roll back: new migration with the old bodies of 0326-0328's functions (and drop the new ones). Long: 20 functions. Fix forward first.

### 4 (SOLAR-749, 748)
- Ships: settings of a plant nobody keeps can be deleted, off (LET_GO_ON 0). Privacy, PAIA and terms text.
- Order: backend, then page. Functions: none. Old page, new page: fine.
- Migration: 46 ms. **Dump: yes** (private.plant_purge is dropped).
- Check: `select value from public.app_config where key = 'LET_GO_ON'` is 0; `select * from plants.unkept()` (the list, deletes nothing); billing-delete and history-delete clean; three pages show "2 December 2026".
- Roll back: LET_GO_ON 0 is the way back. Pages: revert. The dropped table and procedures come from the dump only.
- Text true with the switch off: all lines about what stays (names, settings, location, equipment). Lines true only with it on: none. The page's "stay" lines become false the day it goes on: privacy, Locked plants ("The plants' names, settings, location and equipment stay") and Your account ("The plant's name, settings, location and equipment stay").
- Lines that wait for a later release: terms "or to yearly" and the same-plan yearly line (5); "error reports up to one year" (6); a removed user's tokens (6, only for a user deleted in the Supabase dashboard).

### 5 (SOLAR-755, 758, 759, 761-766)
- Ships: billing rules, refund claim, alerts by name.
- Order: backend, then functions, then page, best outside 05:45-08:15 SAST. Functions: billing, job-check, error-alert, notify (email, text, heartbeat): let release deploy all.
- Old page + new backend: pays, upgrades, cancels; monthly to yearly on the same plan is refused. No double charge (93 of 96 on main's function). New page + old backend: the sum shown is ignored; a same-plan yearly tap is refused plainly; nothing charged.
- Old function + new database (gap or rollback): safe for refunds. It is given one refund a run, claimed for it, and only when our record says the sum. The rest wait for the new function; each is alerted after 26 h, or at once if failed. New function + old database: sends no refund.
- In the gap a refund that was due before the migration waits 10 minutes, as an old function may be sending it.
- Before it, read only: `select r.reference, r.amount_minor, pa.amount_minor from billing.refunds r join billing.payment_attempts pa on pa.id = r.attempt where r.reason not in ('manual', 'card_check', 'reversed') and r.status = 'processed' and r.amount_minor < pa.amount_minor`. A row: compare with Paystack. Main's webhook can take a part refund made by hand for ours, and the rest was never sent; 0335 stops it but mends no old row.
- Migration: 0330-0337: 31, 35, 39, 39, 33, 58, 35, 65 ms. **Dump: yes** (0335 rewrites refund rows): billing.*, auth.users, config, logins.
- Check: `select * from billing.refunds where status not in ('processed', 'closed')`; billing.alerts(); one job-check heartbeat; admin@ gets one mail per failing check (many_switches is already open); webhook log 200; no new charges.
- Roll back: functions and page to the older commit work on the new database. Refunds: no need to stop billing-run. While rolled back, a refund that was tried, disputed or partly refunded by hand since waits; go forward soon. Never put back an older billing.run or billing_v2 body. Database: fix forward.

### 6 (SOLAR-750, 756, 757)
- Ships: error reports over 364 days deleted nightly (04:48 UTC); a login's token goes with it; clean-up script (not run); DEPLOY text.
- Order: backend only. Functions: none. Pages: fine.
- Migration: 35 ms. Dump: yes, if a copy of error reports over 364 days is wanted: the job deletes them at the next 04:48 UTC. Nothing old may exist.
- Check: `cron.job` has client-errors-trim active (one job more than before); error count; `reports/solar-757-left-tokens.sql`.
- Roll back: `cron.unschedule('client-errors-trim')`, drop trigger login_secret_clear by a new migration. Deleted rows don't come back.

### 7 (SOLAR-751, 760)
- Ships: rollback and restore runbook; jobs stop on a restored copy.
- Order: backend, then functions, at once. Functions: all (_shared/errors.ts).
- Old functions + new database: they renew the lease by job_check_inputs and poll_run_started, so nothing pauses. New functions + old database: job-check notes an error (jobs_renew missing), jobs go on.
- Migration: 42 ms. Dump: no.
- Check, within 20 minutes of the migration: `select until from private.jobs_lease` moves on and is ahead; reader groups start; job-check beat. If not: `delete from private.jobs_lease`.
- Roll back: `delete from private.jobs_lease` turns every job on at once; later a new migration with the old bodies.

## Joining

- Join safely: 1 + 2 + 3 (figures only), and 5 + 6 (no shared function; 6 is small and undone on its own). That gives four: A = 1 + 2 + 3, B = 4, C = 5 + 6, D = 7.
- 6 can't join 4 or go before 5 as built: 0338 is above 5's numbers. It would need new numbers and the suites again.
- 4 and 5 on the same day: 4's "or to yearly" line is early until 5 is live.
- Must not join: 7 with anything (its stop can pause every job), 3 with 5 (a figure fault and a money fault are undone in different ways), 4 with 5 (a delete rule and a money rule, each with its own dump).

## Owner-visible changes

| Release | Owner sees |
|---|---|
| 1 | Nothing |
| 2 | Saved's % can differ from before; equals Home's with no grid use |
| 3 | At midnight 0.0 kWh, R0, Independence a dash, no peak; no loading bars |
| 4 | Privacy, PAIA, terms text of 2 December |
| 5 | Yearly mail 60 days before; same plan monthly to yearly is paid now; changed sum shown before Pay; late yearly payment honoured; refund waits on a dispute; Brynne: a mail per failing check and money fault |
| 6 | Nothing |
| 7 | Nothing |

## Two fixes decided 3 Dec

Commit 35a345ca, then the review fixes. Migration numbers unchanged: 0335 and 0337 edited. B is in billing_v2, the one door every refund path passes. A function that claims says so (`claims`); one that doesn't is given a refund only by billing.refund_unclaimed.
- 0335: names no refund (0337 does); every refund not yet sent is held 10 minutes; record_refund drops an old answer after a newer claim, and never undoes a failure.
- 0337: the job list keeps the sum; refund_unclaimed; billing_v2.
- billing/index.ts: `claims: true` on run and apply_payment.

| Check | Result |
|---|---|
| npm test, test:state, test:deno, fresh database, final code | 0 / 0 / 0 |
| Billing mock, new function and database | exit 0, 122 of 122 |
| Refund gap: old function, new database | exit 0, 4 of 4 |
| Refund gap: new function, old database, then migrated | exit 0, 8 of 8 |
| Refund gap: old function, acab2ab6's database | exit 1, 3 of 4 fail (part refund sent whole, one sent twice) |
| RG checks in billing-state-tests on acab2ab6's database (as first written, before the review fixes) | exit 1, 27 fail |
| main's own mock on main's function, new database | 93 of 96: the known booked yearly switch |
| Page rule on acab2ab6's pages | exit 1, 2 findings |

Left to Paystack's own refusal, as today: a payment answer an old function is working on at the second 0335 lands; a hand refund made while an old function's job holds a whole one.
Not run again: billing stress, midnight load, staging, migration timing.

## Not proven

- Live data, live timing, Supabase's CLI push with live traffic, the deploy gap's real length.
- Paystack test key and card pages (run.sh real); a real dispute or refund notice; a tunnel.
- Screens at 390 and 1280 px (no browser work done), real midnight recording, iPhone.
- load-test/v3/hold-check.mjs (500-plant fleet with history queued): not run, the other stacks shared the memory.
- JOBS_OFF with real functions on 0339 (760's own run was on its branch). A restored physical copy.
- poll_commit_v2 under the migrations; suites at 02:00 and 11:30 SAST; Deno functions on Supabase itself.
- The midnight load test comes from the dropped t3/spread-midnight-rebuild, not from a merged suite.

## Mistakes

- The first migration run emptied its own plants (above); run again.
- Two figures-same runs crossed midnight or 00:15 and showed false differences; a clean run passed.
- A scratch worktree was removed with --force once (only a copied file in it).

# Second part (branch t3/release-rehearsal-2, 3 Dec)

From 9ab8f9b3 (frozen: source of R-A to R-D). Local only.

| Step | Commit | npm test / test:state / test:deno |
|---|---|---|
| R-E: SOLAR-769 (e16ec8c0) | bce0db4e | 0 / 0 / 0 |
| R-E again: SOLAR-769 (57c5516e), on top of R-F | be8b22c4 | 0 / 0 / 0 at 03:19 SAST |
| R-F: SOLAR-767 (0338, 0339, 0340 now 0340, 0341, 0342) | 652bdcd4 | 0 / 1 / 0: the test file's two ends merged wrong, mine; fixed in the next |
| Review fixes | 022f4068 | 0 / 0 / 0 |

| Check | On | Result |
|---|---|---|
| Billing mock, new with new | 022f4068 | exit 0, 136 |
| Refund gap: main's function, new database | 022f4068 | exit 0, 4 |
| Refund gap: new function, main's database, then migrated | 022f4068 | exit 0, 8 |
| 9ab8f9b3's function and its mock, new database | 022f4068 | exit 0, 122 |
| New function, 9ab8f9b3's database and mock | 022f4068 | exit 0, 122 |
| Two-connection races (offer, refund, given plan, lock order, let-go, history) | 022f4068 | in test:state, 0 |
| Billing stress 500 and 5,000 | 9ab8f9b3 | exit 0, 17 pass |
| Billing stress 500 and 5,000 | 022f4068 | exit 0, 17 pass |
| Midnight load, twice each (bar 3,500 ms) | 9ab8f9b3 | 1,461 and 1,473 ms |
| Midnight load | 022f4068 | 1,425 and 1,478 ms |
| Staging, tenancy, settings (real functions, cron) | 022f4068 | 0 / 0 / 0; the job lease is ahead |
| 0324-0342 on main's schema with data and saves | 022f4068 | 28-99 ms each, 170,676 saves, 0 errors, slowest save 88 ms; one session waited 38 ms at 0337 |

R-F: 0340 35 ms, 0341 50 ms, 0342 37 ms, no table lock.

## Conflicts and rebuilt functions

- R-E: none.
- R-F: package.json and billing-state-tests (both sides kept). billing.run (0341) and public.billing_v2 (0341, 0342) rebuilt from the merged source: 765's sum, claim and one-a-run, 767's booked plans and cancel. The other 20 functions 767 rewrites were not changed on our side since ac78b938, so they are 767's.
- 767 adds no cron job. Its renewals, emails and notices go through call_fn, so 0339 stops them on a restored copy. The deletes it leads to are held too. Runbook: rows for a given and a booked plan.

## 767 beside 749 and 748

Deletion agrees: on a free plan (also with a booking) settings and readings stay; after the account is deleted they go, with LET_GO_ON. Test A16 in plant-let-go-tests.sql.

Wording that didn't match (now approved and on the pages for R-F, reports/solar-767-legal-lines.md):
- Privacy, Offers and reminders: lists free-week mails, not the two free-plan mails (14 and 2 days before, and at the end).
- Privacy, Readings with no plan: names the free week and a paid plan, not a free plan. The code keeps 30 days there too.
- Privacy, Readings / terms line 78: "while that account has a plan or a free week": a free plan counts, "plan" covers it.
- Terms: "Starting a plan opens Paystack's payment page with the total": on a free plan it is booked; with a saved card no page, with none a card check of R1 that is sent back. Nothing is charged until the free plan ends.
- Terms: "A paid plan starts as soon as you pay": a booked one starts and is charged at the free plan's end. The line on the 7-day right rests on it.
- Terms: "Cancel any time... Your plan runs to your billing date": an unpaid first charge is cancelled at once.
- Privacy: the reason a plan was given ("launch tester") is kept in the account log after a delete.
- The go-live clean-up script refuses, as a whole, while a test account has a given plan ("a paid plan is running"): end it first.

## Releases

### R-E (SOLAR-769)
- Legal pages don't go with R-E. If it goes before R-F, build its commit as t3/solar-769-midnight 57c5516e merged on the released main, never from t3/release-rehearsal-2's head (that holds R-F, its pages and migrations). Then `git diff --exit-code t3/release-rehearsal <R-E commit> -- public/terms.html public/privacy.html public/paia.html` must be 0 (or show only a release-day date): Never release 57c5516e itself: it starts from acab2ab6, whose privacy and PAIA pages still name Infobip. Its own commits touch no legal page, so a merge keeps the released ones. The lines live till R-F are today's approved ones, true while 767 isn't live.
- R-F then brings the whole of both legal pages; its own check below stops the old lines leaving with it.
- Ships (57c5516e): the pages take the plant's day from the server's time and its zone; an empty graph at midnight on every device; a reading's time and age from the server's time and the plant's zone on every screen, the offline page too. Page only.
- Order: after R-A (it draws on 753's page). `npm run release` needs no function or migration. Own release, or with any page-only one. Can join R-A if R-A is not out yet; not R-C.
- Old page + new backend and the reverse: nothing on the server changes.
- Check: Live, Solar, Grid, Home open with no console error; a device 3 hours off shows the plant's day; real midnight by eye.
- Roll back: Cloudflare to the older deployment, then revert with a higher version.

### R-F (SOLAR-767)
- Ships: a free plan given by command, its end, mails, notices, booking, cancel of an unpaid first charge, and the approved legal lines (reports/solar-767-legal-lines.md) on terms and privacy.
- On release day: set "Last updated" on terms.html and privacy.html to that day. The branch leaves it as it was.
- Before the release: `git diff --exit-code t3/release-rehearsal-2 -- public/terms.html public/privacy.html` shows only those two dates, so no older line came back in a merge.
- Order: after R-C (it needs 0335-0337) and R-D (its numbers follow 0339). Backend, functions (billing, notify, all that use _shared/text.ts), page. Best outside 05:45-08:15 SAST.
- Join: with R-E only (a page). Not with R-C or R-D.
- Old page or function + new database: 122 of 122. Old function + new page (a function rollback with the new page still live): a booking review confirmed after the free plan ended charges at once; a first-charge cancel tapped after it was paid elsewhere books a cancel (the owner can undo). So roll back page and function together, page first. No account has a free plan until Brynne gives one, so do that last.
- New function + old database: 122 of 122 on 9ab8f9b3's. Its `book` is ignored there: never put an older start_checkout back.
- Migration: 35, 50, 37 ms. Dump: no table dropped or rewritten; not needed.
- Check (read only): `select key from billing.outbox_kinds where key like 'free%'` is 2 rows; billing.alerts() as before; today's free accounts unchanged; `given-plan.mjs give <email> --months 6 --live` without --write prints a plan and changes nothing (its own read-only query).
- Roll back: page, then functions. Database: fix forward. Booked plans keep their day.

## Review (gpt-6.2-sol)

Fixed: a refund handed to an old function between 0335 and 0337 had no hold (0337); a late cancel of an unpaid first charge cleared a newer paid plan's drops (767, 0342, test GB90).
**Must also go on 9ab8f9b3: the 0337 change in 022f4068** (the hold at its end). Proved by hand: a row made between 0335 and 0337 could be claimed at once before; now not for 10 minutes, and it is asked first. No suite can cut a migration there.
Not fixed: an old function with the new page (R-F above). A new function on main's database leaves a card check's refund unsent until the database goes forward (database rollback is not a path). One account deleted at the second the job reads its plan makes that run fail whole; the next is 3 minutes later (on main too). Optional, 769: Grid, Live and Solar tiles used the device clock for an old reading's date; 57c5516e says it fixes that (not reviewed here).

## Not proven

- Everything under Not proven above, still: live, card pages, screens, real midnight.
- 767's pages and mails on a screen; given-plan.mjs --live; the CLI push itself.
- 767 on a restored copy with real functions and JOBS_OFF (only by the jobs-off test and by reading).
- The frozen branch itself is unchanged. 9ab8f9b3 with only 022f4068's 0337 was run in a scratch copy: npm test, test:state, test:deno 0 / 0 / 0. Not its stress or mock.

## Mistakes

- Two test errors of mine in the merge (the joined test block, the account names), found by test:state and fixed.

# Third part (3 Dec)

t3/release-rehearsal is a5a38e60: 9ab8f9b3 plus only the four 0337 lines of 022f4068. It is frozen again and is the source of R-A to R-D. Merged into t3/release-rehearsal-2 (259006a2, no file changed: its 0337 is the same).

| Check on a5a38e60, fresh databases | Result |
|---|---|
| npm test / test:state / test:deno | 0 / 0 / 0 |
| Billing mock | exit 0, 122 |
| Refund gap, main's function, new database | exit 0, 4 |
| Refund gap, new function, main's database, then migrated | exit 0, 8 |
| Billing stress 500 and 5,000 | exit 0, 17 pass |

Where the second part says 9ab8f9b3 is frozen or must get the 0337 lines: done, read a5a38e60. Legal lines for 767: approved 3 Dec and on this branch's pages (reports/solar-767-legal-lines.md).
