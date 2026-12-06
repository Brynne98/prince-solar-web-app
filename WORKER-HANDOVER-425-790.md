# Worker handover, 6 Dec 2026 (~17:00 UTC)

Report to control 10: thread `mcp:fcefcb6c-d925-45e6-bc5b-348989470ae9` (t3_thread_send). Short, plain.
Read first: repo CLAUDE.md, ~/.claude/CLAUDE.md, COMPONENTS.md, DEPLOY.md, memory MEMORY.md.
Plane: workspace brynne98, project 5396538e-2e09-4a5d-ac7c-db277a565664.
Reviews: Sol (codex gpt-6.2-sol, reasoningEffort high) AND Neon (antigravity gemini-4-neon, thought_level high), in parallel via delegate_task, diff + brief only. Fix high/medium, list lows.
No release in :25-:35, :55-:05 UTC, nor 21:55-22:20 UTC. Push/release only on control's GO.

## Setup
- This worktree: /Users/brynneprince/.t3/worktrees/prince-solar-web-app/t3-9ae5777a-c846005c53c0a764, branch `t3/system-work-closeout` (SOLAR-425).
- Second worktree (mine, made with git worktree add): .../scratchpad/w790 = `/private/tmp/claude-501/-Users-brynneprince--t3-worktrees-prince-solar-web-app-t3-9ae5777a-c846005c53c0a764/40d82c3a-248e-4d30-9062-30294d1488e7/scratchpad/w790`, branch `t3/solar-790-grid-scale` (item 7a, stacked on 425). node_modules there is a symlink to this worktree's. Remove the worktree (`git worktree remove`) when done.
- Own local Supabase stack `solar-425`, db port 59322 (STATE_DB_URL=postgresql://postgres:postgres@127.0.0.1:59322/postgres). Its config copy: .../scratchpad/sb425 (rsync supabase/migrations into sb425/supabase/migrations, then `supabase db reset --local` there for a fresh db). Stop it at the end (`supabase stop` in sb425). Other workers use 57322/58322: never touch them.
- The db right now: 425 migration as 0410 + 7a's 0411 applied by hand, schema_migrations rows 0410/0411. Reset before using it.
- Prod reads: `supabase db query --remote --read-only -o csv "..."` from this worktree (linked via supabase/.temp, copied in).
- .env in this worktree is a copy of the main folder's (gitignored).

## 1. SOLAR-425 (In Progress): READY, GO given
- Head b1a65904 on t3/system-work-closeout: renumbered to v0.78.60 / migration 0409 (supabase/migrations/0409_admin_sees_plants.sql). Code is 89a6e063 + renumber.
- Control's GO with order: worker 22's SOLAR-771 (v0.78.59/0408) goes live first. Wait for control to say 771 is LIVE. Then: rebase on origin/main, keep 0409/v0.78.60 (check config.js + _shared/errors.ts), `node scripts/db-files.mjs --write` if needed, npm test + admin-tests (`node scripts/admin-test.mjs`) on a fresh reset, push (`ssh -T git@github.com` must say Brynne98; `git push origin HEAD:main`), wait for GitHub checks, then `npm run release` from a clean clone of main (see memory release-from-clean-clone). Report LIVE to control, comment proof on SOLAR-425, move it to Done.
- Proof so far: npm test 0, test:state 0 (on 423a7f04, db side unchanged since), test:deno 0 (211), admin-tests 131 checks. security-review clean. Sol r1/r2, Neon r1/r2 taken; Sol r2 #1 declined with control's ok (admin with no live plan of his own lands in Setup).
- Done for it already: SOLAR-700 comment (hide settings controls on view-only plants).

## 2. SOLAR-790 item 7(a): grid scale by date (branch t3/solar-790-grid-scale, w790)
- Commits on top of 425: q_grid_scales migration (0411, placeholder: ask control for the number after 425), totals.ts gridScales/atDay/atMonth, plantfeed.ts GridMul per row, types.ts, tests (history/grid_test.ts, scripts/reading-fixes-test.mjs section 5), mirror file + types.
- Proof so far: npm test 0, test:deno 0, reading-fixes ok. test:state was stopped mid-run (got to silent-inverter-tests, all ok), rerun it.
- Sol r1 findings, NOT yet fixed (Neon r1 was cancelled, rerun it after the fixes):
  1. High: held months are never fetched again, so days stored with today's scale stay wrong. Version the held check or requeue affected months. (Today no prod plant has a change: all inverters' spans start the same day, checked inverter_5m. So this matters for future changes; decide with control.)
  2. High: the last part is replaced by q_grid_feed_scale. A slave that stops reading but stays listed drops spans to x1 after 2 days while q_grid_feed_scale stays x2, which wipes the dated change. Keep the live scale apart (only for wait), keep the dated parts. Add a regression case.
  3. Medium: the inner join drops edges where every span has ended, so the old scale runs across a plant-wide gap. Keep empty edges at x1; test a gap.
  4. Medium: current month row is month-to-date but atMonth averages all days, including future ones. Cap at today (plant-local). Test it.
  5. Medium: plants.day_check scales counter deltas with today's scale. Use the scale for p_day.
- Then: ask control for version + migration number, READY note, release on GO.
- Decided with control: (b) admin override skipped, filed as SOLAR-841 (Feature). Per-inverter battery sign and grid sign skipped. SOLAR-790 comment already says what item 7 ended as; add "built" once 7a is live.

## 3. Queue after 7a
- Item 4: done already (on main); noted on SOLAR-790.
- Item 3 (agg_minute out) and item 2 (old 5-minute tables out, own release after a prod dump): plans sent to control; wait for its GO and split decision. 25 functions read agg_minute, 17 read readings_5m/agg_5m/strings_5m/inverter_history_5m (list: grep -rlw in supabase/schemas/functions).
- Then SOLAR-677 (nightly drop NOWAIT lock: check prod for undropped days, fix or close), then SOLAR-772 (find a real 60-min stop and a false one in prod notices since v0.76.19; close with proof or report).

## Notes
- Item 5 (reader deadline) done: commented on 790. Both 20 s+ reader runs were poll_commit timeouts during migrations.
- Item 1 self-check (7 Dec 03:23 UTC) and item 6 (~11 Dec) are control's to track.

## Control 10 decisions, 6 Dec ~17:05 UTC (after the handover)
- Item 4: closed (already noted on 790).
- Item 7(a): Sol finding 1 (held months never refetched) is an accepted known limit: no prod plant has a changed inverter set today. Noted on 790. Fix findings 2-5. Ask control for the number when READY.
- GO plan 3 after 7(a), in two releases:
  - 3a: move the agg_minute readers only, with a per-reader equality test each, plus a 24 h prod read-only compare (old vs new answer per plant). Writers untouched.
  - 3b: stop the writers, only after 3a has run live a day with no difference.
- Then plan 2, as its own release. Extra step before the drop: prove no history is lost (history is kept forever). For every plant-day in the 4 old tables (readings_5m, agg_5m, strings_5m, inverter_history_5m), the blocks hold that day with the same day totals: a count plus a per-plant diff of 0, or each gap explained. Then the prod dump to ~/Backups/prince-solar/<date>-pre-<mig>/ and a restore test, then the drop.

## Worker 2 state, 6 Dec ~18:30 UTC
- SOLAR-425: LIVE v0.78.60 / 0409 (5b04a7f) 18:05 UTC; proof on ticket; Done.
- 7a: READY sent to control. Branch t3/solar-790-grid-scale head c8a5030e in w790, rebased on 5b04a7f, v0.78.64 / migration 0412. Not pushed. Waits for .62 (715+840, 0410/0411?) and .63 (770) to ship, then control's GO. Before push: rebase on main, check config.js/errors.ts say v0.78.64, fresh reset, npm test + test:state, push, checks, release from scratchpad clone `.../40d82c3a.../scratchpad/release` (pull first). After live: comment on SOLAR-790 ("7a built"), remove w790 worktree.
- Proof for 7a: npm test 0, test:deno 0 (222), test:state 0. Reviews Sol r1-r4, Neon r1-r3 done.
- SOLAR-677, 772: moved to worker 23.
- Next: 3a (agg_minute readers only, equality test each, 24 h prod compare). Leave plants.now_build / now_due_run readers to worker 22/23 (SOLAR-839). Then 3b, then plan 2.
- Background runs die when this session restarts: run long tests with nohup + a .done file, watch with Monitor.
- 3a (~18:50 UTC): branch t3/solar-790-agg-readers in THIS worktree (off main 918ecb7f = v0.78.62), head 40b5a516. Migration 0413_agg_minute_readers.sql (number to confirm). Done: soc_at, email_plant_apply chargePct (calls soc_at), alerts_now, alerts_minute -> raw readings; has_history drops agg_minute. Test scripts/agg-readers-test.mjs (in test:state, old def from git BASE 5b04a7fc). Prod read-only checks matched.
  Found: agg_minute holds 'invhistory' refilled minutes (not in readings) -> past readers need blocks (5-min grain, no exact equality). Asked control: tolerance for q_by_hour; A (plantfeed minutes, q_day_agg, batt_sign_detect -> 3b); B (history coverage -> blocks); worker 23 owns login_word, api_overview/api_health, email_sweep?
