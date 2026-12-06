# Worker handover, 6 Dec 2026 (~19:20 UTC): SOLAR-790 7a release + plan 3a/3b/2

Report to control 10: thread `mcp:fcefcb6c-d925-45e6-bc5b-348989470ae9` (t3_thread_send). Short, plain.
Read first: repo CLAUDE.md, ~/.claude/CLAUDE.md, COMPONENTS.md, DEPLOY.md, memory MEMORY.md.
Plane: workspace brynne98, project 5396538e-2e09-4a5d-ac7c-db277a565664. Done state c00a0c78-612e-4603-95d9-e3a1d8786b52.
Reviews: Sol (codex gpt-6.2-sol, reasoningEffort high) AND Neon (antigravity gemini-4-neon, thought_level high), in parallel via delegate_task, diff + brief only, read-only. Fix high/medium, list lows.
No release in :25-:35, :55-:05 UTC, nor 21:55-22:20 UTC. Push/release only on control's GO. Kill only processes you started, by PID.
Background runs die when the session restarts: run long tests as `nohup sh -c "...; echo \$? > X.done" & disown` and watch X.done with Monitor.

## Paths
- Worktree A (this one): /Users/brynneprince/.t3/worktrees/prince-solar-web-app/t3-9ae5777a-c846005c53c0a764, branch `t3/solar-790-agg-readers` (3a).
- Worktree B: `S/w790`, branch `t3/solar-790-grid-scale` (7a). S = /private/tmp/claude-501/-Users-brynneprince--t3-worktrees-prince-solar-web-app-t3-9ae5777a-c846005c53c0a764/40d82c3a-248e-4d30-9062-30294d1488e7/scratchpad. node_modules there is a symlink to A's. Remove with `git worktree remove` after 7a is live.
- Local Supabase stack `solar-425`, db port 59322: STATE_DB_URL=postgresql://postgres:postgres@127.0.0.1:59322/postgres. Fresh db: `rsync -a --delete <worktree>/supabase/migrations/ S/sb425/supabase/migrations/ && (cd S/sb425 && supabase db reset --local)`. Stop at the very end (`supabase stop` in S/sb425). Others use 57322/58322: never touch.
- Release clone: S/release (clean main, npm ci done). `git pull --ff-only origin main` there, then `npm run release`.
- Prod reads: `supabase db query --remote --read-only -o csv "..."` from worktree A. The read-only role cannot run most functions (permission denied): inline the SQL or copy rows locally (see scripts/agg-readers-compare.mjs).

## 1. 7a (grid scale by date): READY, GO given
- Branch t3/solar-790-grid-scale head c8a5030e (on 5b04a7f): v0.78.64, migration 0412_grid_scale_from_date.sql. Not pushed.
- GO from control: once control says v0.78.63 is LIVE: rebase on origin/main (check config.js + supabase/functions/_shared/errors.ts say v0.78.64, migration still 0412 and the next free number), fresh reset, npm test + test:state (and test:deno), `ssh -T git@github.com` says Brynne98, `git push origin HEAD:main`, Guard + Tests green, release from S/release outside the windows. Report LIVE.
- After LIVE: totals check on 538820 vs before. Before snapshot: S/totals-538820-before.csv (plant_energy rows, 204). Expect no change (538820's inverters all start the same day, one part). Query: `select e.plant_id, e.bucket, e.period, e.imp_kwh, e.exp_kwh, e.pv_kwh, e.synced_at from public.plant_energy e join plants.plant_info i on i.id = e.plant_id where i.vendor_id::text = '538820' order by e.bucket, e.period`. Also `select public.q_grid_scales(538820)` can't run read-only; compare rows after the next totals step (synced_at newer).
- Then comment on SOLAR-790 that 7a is built and live (proof), remove worktree B.
- Proof so far: npm test 0, test:deno 0 (222), test:state 0. Sol r1-r4, Neon r1-r3 done. Known limits (agreed): held months not refetched after a set change; plant-wide gap carries the scale before; an inverter counts 2 days past its last reading.

## 2. Plan 3a (agg_minute readers), branch t3/solar-790-agg-readers in worktree A
- Head c6f45b95 (off main 918ecb7f = v0.78.62). Migration 0413_agg_minute_readers.sql (number to ask control).
- Done: soc_at, email_plant_apply chargePct (calls soc_at), alerts_now, alerts_minute -> raw readings; billing.has_history drops agg_minute; q_by_hour -> plants.block_slots.
- Tests: scripts/agg-readers-test.mjs (in test:state; old def from git BASE 5b04a7fc as pg_temp copy). scripts/agg-readers-compare.mjs (prod data copied locally; q_by_hour charge within 1 point on all 8 plants; the watt fields are shown nowhere). npm test 0. test:state was running at handover: S/state3a.log, exit code in S/state3a.done.
- Remaining in 3a: point B, history coverage: history.start, missing, check_queue, progress, ready, floor_ts read agg_minute "is this minute present" (incl. source 'poller_partial'). Move to block coverage (plants.plant_5m covered_s / plants.block_rows). Control's rule: a slow logger (slave uploads every 5 min, 288 samples/day, memory slave-inverter-feed-is-stale) must never count as a gap, or history refetches loop. Prod compare of the gap queue must show no new gaps on 538820/495944 from the change alone. Own step, old-vs-new tests, the history race/skip tests green.
  floor_ts: plant_5m min(ts) is a block start, up to 4 min before the first minute (5 mock plants differ by 120 s on prod).
- Found: agg_minute holds 'invhistory' (history refill) and 'plantfeed' minutes the raw readings never had -> past readers need blocks.
- Then: Sol + Neon review, READY, ask control for version + migration number.
- Owned by worker 23 (SOLAR-839), leave: plants.login_word, public.api_overview, public.api_health, public.email_sweep, now_build/now_due_run.

## 3. Plan 3b (writers, after 3a ran live a day with no difference), then plan 2
- 3b: plant feed writes its minutes into the blocks (plant_5m/inverter_5m sn ''), not agg_minute (A, agreed). Moves with it: q_day_agg (history day step scales the feed with it), batt_sign_detect (writes agg_minute). Writers to stop: poll_commit's agg insert + its gap check (prev_ts from agg_minute/agg_5m), q_insert_recovered, agg_minute_rollup, rollup_old_days' agg part, history_delete_run's agg delete, poller extract.aggregate, history plantSpine.
- Plan 2 (own release): move readers of readings_5m/agg_5m/strings_5m/inverter_history_5m to blocks; prove no history lost per plant-day (count + per-plant day-total diff 0 or each gap explained); prod dump to ~/Backups/prince-solar/<date>-pre-<mig>/ and a restore test; then drop.

## Done this session
- SOLAR-425 LIVE v0.78.60 / 0409 (5b04a7f) 18:05 UTC; proof on ticket; Done.
- SOLAR-677, 772 moved to worker 23.
