# SOLAR-715: where every energy figure comes from (audit, 30 Nov 2026, main c5d95d77)

`S` = `supabase/schemas/functions`, `F` = `supabase/functions`. Read only.

## Sources

| Family | Computed in | From |
|---|---|---|
| Today's totals: pv, load, imp, exp, chg, dischg (2 dp); saved (2 dp); independence (1 dp) | `S/plants/now_build.sql:189-222` → `plants.now.answer.today` → `api_overview.state` → `public/data.jsx:182-226` | `agg_minute` W per minute / 60000; sums to 10 min ago kept in `plants.now.sums` |
| Live watts: pv, load, grid, batt, soc | `S/public/api_overview.sql:91-99` (`totals`) | newest `readings` row per inverter, rounded per inverter then summed |
| Past days, week, month | `S/public/_plant_day_energy.sql` via `api_energy`, `api_trends_daily`, `span_figures`, `now_trends` | finished day: `plant_energy` day row (brand counters, 0.1 kWh, grid × `q_grid_feed_scale`); unfinished, last 14 days only: `agg_minute` |
| Year, lifetime | `S/public/api_energy.sql:21-29` | `plant_energy` month rows; client swaps in this month from day rows (`public/tabs.jsx:492-506`) |
| Trends | `S/plants/now_trends.sql` (+ `slice_energy`, `slice_coverage`, `now_change`) | `_plant_day_energy` + slices of `agg_minute` / `agg_5m` |
| Day series (charts) | `api_history` → `q_day_agg` | `agg_minute` 5-min `round(avg)`, `agg_5m` where minutes are gone; battery sign flipped |
| Peaks | `q_day_peak` | max single minute of `agg_minute` (else `agg_5m.*_max`) |
| Flows (all 7) | client only: `dayFlows` `public/tabs.jsx:544-570`, scaled and rounded in `dayShares` `:1023-1060` | 5-min day series; totals from `dayTotals` `:1061` (today: `plants.now`; past day in 30: `api_trends_daily` row) |
| Power flow live splits | client: `public/flow.jsx:77-86`, `splitFoot :187-206` | live watts |
| Saved, independence formula | 4 copies: `now_build.sql:220-221`, `now_trends.sql:64-69`, `S/public/independence_pct.sql`, `F/_shared/figures.ts:7-11` (client periods + emails) | |

Formatters: app `public/components.jsx` `fmtEnergyParts :83`, `fmtEnergySmart :76` (0.1 kWh; MWh 2 dp from 1000), `fmtKwh :71` (1 dp, no MWh), `fmtPowerParts :25`, `fmtMoney :116`, `fmtMoneySmart :121`. Email `F/_shared/email.ts` `kwh() :530` (1 dp under 100, whole 100-999, MWh 2 dp), `rand() :546` ("R" hard-coded).

## Overview (Live tab, `public/tabs.jsx:138`)

| Figure | Shown | Computed | From |
|---|---|---|---|
| Made / Home / Imported / Exported, Today | `MiniStat :360-371` | `now_build` `today.*` | `agg_minute` |
| Same, Week to Lifetime | `:331` | client `periodTotals :492` | `api_energy` rows, today's row replaced by `a.*Today`, this month rebuilt from days |
| Independence, Today | `:364` | `now_build :221` | today sums |
| Independence, Week+ | `:337` | client `independence()` `figures.ts:10` | period totals |
| Saved, Today / Week+ | `:373-378` | `now_build :220` / client `saved()` `figures.ts:7` | today sums / period totals |
| Trend badges | `TrendBadge :432` | `now_trends` | see Sources |
| Off-grid Independence | Grid tab `:1330` | hard-coded 100 | |

## Power flow (`public/flow.jsx`)

| Figure | Shown | Computed | From |
|---|---|---|---|
| Node watts | `:213-247` | `api_overview.totals` | `readings` newest minute |
| Battery state, time to empty/full | `:62-72` | `now_build :167-187` | newest `agg_minute` |
| Charge %, usual % | `:230`, `:55` | `totals.soc`; `q_by_hour` via `tabs.jsx:155-157` | `readings` |
| Live split bars | `:94`, `:113` | client `:77-86` | live watts |
| Today column: Made, Charged, Discharged, Imported, Exported, Used | `:95-114` | `now_build` `today.*` | `agg_minute` |

## Day chart (`public/chart.jsx`)

| Figure | Shown | Computed | From |
|---|---|---|---|
| Series W, soc | `renderDay ~640-770` | `api_history` / `q_day_agg` | 5-min buckets |
| Past day series | `chart.jsx:585` own `fetchDay(d)` (not the store) | same | same |
| Drag-range kWh | `rangeSummary :802-830`; also `tabs.jsx:820-837` | client integral of 5-min points, `toFixed(2)` | series |

## Solar / Home / Grid tabs

| Figure | Shown | Computed | From |
|---|---|---|---|
| NOW (W) | Solar `:1198`, Home `:1286`, Grid `:1428` | `totals` | `readings` |
| % of panels / % from solar now | `:1199`, `:1260` | client | live watts, `system_kwp` |
| TODAY | `:1201`, `:1288`, `:1430` | `now_build` | `agg_minute` |
| Exported under Grid TODAY | `:1430` | `today.exp`, `fmtKwh` | |
| Peak | `:1167`, `:1261`, `:1364` | `q_day_peak` | `agg_minute` max minute |
| Week / Month / Year / Lifetime | `:1202-1205`, `:1289-1292`, `:1431-1434` | client `periodTotals` | `api_energy` |
| Week / Month trend | `periodTrend :1089` | `now_trends` | |
| Where it went / came from, pie centre | `SharePie :576` | client `dayFlows` + `dayShares` | 5-min series scaled to `dayTotals` |
| Grid "Sent out X: solar, battery, not measured" | `:1459` | same, `fmtKwh` | |
| 30-day bars, best / most day | `DaysBars :871`, `bestDay :859` | `api_trends_daily` → `_plant_day_energy`; today's bar swapped for `a.*Today` (`withLiveToday :996`) | `plant_energy` / `agg_minute` |
| Grid off minutes | `OutagePill :1442` | `api_grid_today` | `private.grid_minutes` |

## Equipment (battery and inverters)

| Figure | Shown | Computed | From |
|---|---|---|---|
| Charge %, power, state | `:1870-1903` | `totals.soc`, `state.battery` | `readings`, `agg_minute` |
| Stored kWh | `:1872` | client soc × capacity | `plant_config.battery_kwh` |
| In / out today | `:1877` | `today.chg`, `today.dischg` (`fmtEnergyParts` / `fmtKwh` mixed) | `agg_minute` |
| In / out since installed | `:1880` | client sum of inverter counters `data.jsx:208-209` | `readings.*_total_kwh` |
| Panels big figure | `EqPanelsCard :1853` | `today.pv` | `agg_minute` |
| Per-inverter today (solar, home) | `:1847`, `:1931` | inverter counters | `readings.pv_today_kwh`, `load_today_kwh` |
| String kWh, usual by now | `:1828-1834` | `api_string_health` integral or `strings.today_kwh` | `strings` |

## Emails

| Figure | Where | Computed | From |
|---|---|---|---|
| Report (week/month/year): Made, Home, Imported, Independence | `F/_shared/email.ts:551-556`; built `F/notify/index.ts:112-192` | `span_figures` + `independence_pct` (0 when home is 0) | `_plant_day_energy` |
| Report Exported | | always null (`notify/index.ts:181`) | |
| Report Saved | `email.ts:557` | TS `saved()` | span totals |
| Report change vs before | `email.ts:536-542` | `pct()` `notify/index.ts:82`, relative % (also for independence) over the whole previous period | |
| Best / busiest day, per-day bars | `email.ts:564-570` | `notify/index.ts:88-98` | day rows |
| History (60 days) email | `email.ts:472-492` | `span_figures`, `perDay`, `best` | `_plant_day_energy` |
| Alerts: battery %, temperature | `F/_shared/text.ts:735-890` | `email_plant_apply.sql`, `soc_at`, `email_hot_days` | `agg_minute.soc`, `readings` |

## The same figure in more than one place

1. Today's energy: `now_build` (cards), `now_trends` `slice_energy` (trend slice), `api_energy` / `api_trends_daily` today rows (discarded by client), client drag-range integrals (`toFixed(2)`), unused `fetchDay.totals` (`data.jsx:318-321`).
2. Past day: brand counter (`plant_energy`) when finished, `agg_minute` when not, and only within 14 days; flows from 5-min series scaled to that total, the rest "Not measured".
3. Flows: client only, from the 5-min series; Power flow's live splits are a second client calculation.
4. Independence: 4 formulas; null vs 0 at zero home; off-grid hard-coded 100; app trend is a point change, email trend a relative %.
5. Saved: SQL today, SQL trends, TS for periods and emails; emails print "R" whatever the currency.
6. Periods: client `periodTotals` sums day rows, swaps today and rebuilds this month; year/lifetime from month rows with no finished-row rule.
7. Rounding: app 0.1 kWh / 0.01 MWh; email `kwh()` 1 dp / whole / MWh without pre-rounding; `fmtKwh` beside `fmtEnergyParts` on one card.
8. Per-inverter today (counters) vs plant today (`agg_minute`) on the same card.
9. Battery since installed: client sum of inverter counters.
10. Chart past days fetched by `chart.jsx:585` outside the store; tabs use `useShownDay`.
11. Empty Grid card at phone width shows no 0.0 in its ring (control, 30 Nov): `SharePie` `public/tabs.jsx:576-600` prints the centre figure only when it has parts or a `whole` total of 0.05 kWh or more; an empty day gets the note instead of the total.

## Flows today (all client)

| Flow | Computed | Shown on |
|---|---|---|
| Solar → Home | `dayFlows :552` | Solar "Home", Home "Solar" |
| Solar → Battery | `:553` | Solar "Battery" |
| Solar → Grid | `:557` | Solar "Grid", Grid "Sent out from solar" |
| Battery → Home | `:554` | Home "Battery" |
| Battery → Grid | `:560` | Grid "Sent out from the battery" |
| Grid → Home | `:555` | Home "Grid", Grid "Home" |
| Grid → Battery | `:561` | Grid "Battery" |
| Not measured | `dayShares :1056` | Solar, Home, Grid, Sent out |

Dead code seen: `fetchDay.totals`, `_energy_row.selfSuff`, `battEta` in LiveTab, per-inverter `chgToday`/`dischgToday`/grid counters (`data.jsx:150-158`).

## Handover brief for step (b) (written 30 Nov 2026, 23:45 SAST)

### Where things stand
- Ticket SOLAR-715 (Plane, project Prince Solar), In Progress, parent SOLAR-678. Control thread: mcp:7d50e540-f285-4ba7-a246-a33614ed9e0c. Report there only when a step is done or a decision is Brynne's.
- Step (a) live: v0.71.0 (6cb146f), migration 0298. `plants.day_energy` (one row per plant and day since the first reading: totals as `_plant_day_energy`, 7 flows capped at the totals as shown, measured, independence, final, src_synced, src_refill, has_batt, has_grid), `plants.day_flows_raw`, `day_split`, `day_ratios` (the one saved/independence formula), `day_has`, `day_figures`, `day_energy_run` (cron `day-energy`, `2-27/5,32-57/5`, 300 days a run), `plants.now.flows` cache and `answer.today.flows` (4 dp). Sol and Fable reviews done and fixed.
- Backfill done on production: 1,517 rows, 8 plants, from 2026-04-01.
- Proof (a): `node scripts/solar-715-diff.mjs 60` (read only) — 45 plants, 488 plant-days, 0 past-day differences. 4 differences all on today (30 Nov), up to 0.2 kWh on battery→home at night: the diff read today's flows cache (refreshed every 5 min) a few minutes before the screen's series; re-read at 23:37 gave 27.2 = screen. Timing only.
- 0299 (SOLAR-713, now_trends additive) is on main, v0.71.1 live. Build (b) on main's tip.

### Step (b), agreed with control (30 Nov)
One server function, `plants.now_figures(plant, at)`, called by `now_build`, builds every figure a plant shows into `plants.now.answer.figures`:
- today: totals, 7 flows, saved, independence
- week, month, year, lifetime: totals, flows, saved, independence, trend (folds in `now_trends`)
- days: the last 30 day rows (totals and flows) for the bars and Where it went
Sources: past days only from `plants.day_energy`; today from `now_build`'s minute sums; lifetime adds the brand's month rows for months before the first day row; saved/independence only `plants.day_ratios`.
Emails (report week/month/year, history email) read `plants.period_figures(plant, from, to)`, the same summing function `now_figures` uses.
App store reads `answer.figures`; old APIs stay deployed but unused in (b).

Control's conditions:
1. Speed-up: finished-day sums and coverage for the current and earlier period worked out once per plant per day, kept in a new `plants.now.base` column (no new table). Each 5-min run adds only today and the matching day's slice. Rebuild base on: a day_energy rebuild in range, a refill, a tariff change, a battery/grid setting change.
2. Midnight: the new day's base is built in the same run as the rollover. No minute may show yesterday's base with today's slice. Part of the live check.
3. Spread the 5-minute work across plants (offset due by plant id). The 6.9 s `now_due_run` worst case was every plant on the same `trends_at + 301` tick after the backfill (`now_build.sql:251`, council Sol + Neon). Check the spike again after (b) and report it.
4. Reply size: measure the overview reply for 538820 before and after (bytes and gzip). If the 30 days add more than ~5 KB gzip, send them only when they change (version or day stamp).
5. Proof before the client switch: production diff, old vs new figures for every plant and period equal to the shown precision.
6. Timings: before/after on 538820 and 495944 (read only), a 500-plant projection. Baseline (pg_stat_statements 30 Nov): all-plant now_trends 83 ms; `call plants.now_due_run()` mean 387 ms, max 6,949 ms over 1,674 calls.
7. Reviews: Sol on (b) and (c); Fable on the period/trend maths in (b).
8. Report lines added/removed (not tests, generated, migrations) for (b) and (c).
9. SOLAR-716 (live watts from one source in plants.now, slimmer api_overview, grid_minutes read once, poll_commit_batch wired or deleted, poll-vs-cron race test) follows (b). Don't build it in (b); leave the code ready for it.

### Step (c), after (b) is live and checked
Drop: `api_energy`, `api_trends_daily`, `span_figures`, `now_trends`, `independence_pct`, `_energy_row`, `_plant_day_energy` as a reader (its rule moves into `day_figures`), client `dayFlows`, `dayShares` scaling, `periodTotals`, `withLiveToday`, `useDaily`/`fetchTrendDaily`/`fetchEnergy`, `figures.ts` saved/independence, email `kwh()`. One formatter: one source file shared by app and email; if Babel can't import `_shared/figures.ts`, the build copies it, plus a byte-match test. Card-walk test: every card, shared figures equal, today and a past day.
Stay, and why: `api_overview` (the one reply), `api_history` + `q_day_peak` (288 points per day; a picked day older than 30 days gets its day row here too), `api_grid_today` (outage minutes), `api_string_health`, `api_inverter_history` (equipment), `q_by_hour` (usual charge %), `api_export` (CSV), live watts in `api_overview`.
Also from the audit: empty Grid card at phone width shows no 0.0 in its ring.

### How to work
- Releases: only from the clean clone `/private/tmp/claude-501/-Users-brynneprince--t3-worktrees-prince-solar-web-app-solar-681-logins-plants-3d50509384480e3c/29a49c03-55d6-4b7f-9fe6-e6156703fb2b/scratchpad/release` (`git -C <it> pull -q --ff-only origin main`, then `cd <it> && npm run release`). Bump `public/config.js` and `supabase/functions/_shared/errors.ts` APP_VERSION. Checks green on main first. Standing go-ahead covers merge and release; each release gets its live check (every tab, phone and desktop, light and dark, screenshots).
- Local DB: `supabase start` in a stack folder that symlinks this worktree's `supabase/` dirs; `STATE_DB_URL=postgresql://postgres:postgres@127.0.0.1:<port>/postgres`; gate is `npm test`, `npm run test:state`, `npm run test:deno`, `node scripts/db-files.mjs` (after `--write`). Tests for this work: `scripts/sql/plant-state-journey-tests.sql` "SOLAR-715" blocks.
- Production reads only with `supabase db query --remote=pmakzojwhouamawgszrc --read-only` (that role can't call functions; repeat the SQL plainly, as the diff script does).
- Never write to plants 538820 or 495944 or their logins (the derived-table backfill is fine). No AI attribution anywhere. No force operations.

## Step (b) done (1 Dec 2026, 00:45 SAST)

Live: v0.72.0 (e6f4e443, migration 0300, server and emails) at 00:24, v0.72.1 (d734cbb5, screens, frontend only) at 00:38.

What it is:
- `plants.now_figures` builds today, week, month, year, lifetime, the 30 days (totals and flows) and the trends into `answer.figures` (trends stay at `answer.trends`). Saved and independence only via `plants.day_ratios`. Sums only via `plants.period_figures` (day_energy).
- `plants.now_base` (column `plants.now.base`): the finished days, built in the build that turns the day and again when `plants.base_version` changes (sum of day rows' build times, day-row count, newest brand month sync, month-row count).
- Earlier months: day rows when every day has figures, else the brand month row, else the day rows. A fresh link's month: max(brand month row, today).
- Trends and today's flows at each plant's own second of the 5 minutes (`plant % 300`); stale trends left by a reader's save are due at once; a new day's trends always run.
- `now_save` builds yesterday's day row at midnight (tried advisory lock; `day_energy_run` takes it). `day_energy_run` builds yesterday again after 00:15.
- Emails: `public.period_figures`, `public.plant_days`; reports wait for `public.day_rows_ready` (600 s hold, 2 days max).
- `api_history.figures`: a past day's day row (`public.day_row`, owner only, days before today), for SOLAR-717. The screens take every past day's figures and flows from it; `dayFlows(points)` only for a day with no row.
- Screens: Live periods, saved, independence; Solar/Home/Grid tiles, 30-day bars, Where it went from `answer.figures`. `periodTotals`, `useDaily`, client saved/independence calls removed.

Reviews: Sol (8 findings: 4 bugs, 4 risks, all fixed or answered), Fable on the period/trend maths (3, same as Sol's 2-4, fixed), Sol re-check (5: 3 fixed, 1 answered in a comment, 1 diff-script gap kept).

Proof:
- Gate: `npm test`, `npm run test:state` (plant-state-journey 135 checks, 17 new for (b)), `npm run test:deno` (129), `node scripts/db-files.mjs`: all exit 0. Migration applied from scratch (`supabase db reset`).
- Emails before release: `node scripts/solar-715-b-diff.mjs`: 45 plants, 0 different (last week, last month).
- Production diff after release: 45 plants, 2,119 figures, 23 different, all explained:

| Kind | Count | Cause |
|---|---|---|
| Year, lifetime (538820, 495944) | 12 | old reads the brand's November row, synced 30 Nov 02:15, so misses 30 Nov; the gaps are the 30 Nov rows (36.1, 54.0 kWh). New is right |
| Mock plant lifetime saved | 1 | same, R1 |
| Today/month trends at 00:25 | 10 | the diff re-reads minutes that landed after the trend's build (one minute = 0.01 kWh) |

  86 trends were none by matching-slice coverage and are not compared (the read-only role can't run `slice_coverage`).
- Live check v0.72.1: every tab, 538820 and 495944, desktop light and phone dark, no console errors. Year 5.01 MWh (was 4.97 without 30 Nov). Where it went on 29 Nov (29.3 / 28.9 / 0.7) and 22 Oct (5.8 / 8.1 / 1.1) equal their day rows.

Reply size (538820 `answer`): 2,119 B / 790 gzip before, 7,450 / 2,102 after. The 30 days are 2,524 / 1,022 gzip: under 5 KB, sent every time. The screens no longer ask `api_energy` or `api_trends_daily`.

Timings (`cron.job_run_details`, `now_due_run`):

| | Before (23:54-00:24) | After (00:25-00:33) |
|---|---|---|
| Spike every 6 min | 2.2-3.5 s | none |
| Worst minute | 3.5 s | 1.05 s |
| Other minutes | 11-64 ms | 30-225 ms |

500 plants: about 60 ms a plant per 5 minutes (slices included), so about 30 s per 5 minutes, about 6 s per minute run spread by plant id. Midnight not yet measured: every plant in one zone rebuilds its base and yesterday's row in the same minute. Measure at 2 Dec 00:00-00:05 SAST.

Lines (not tests, generated, migrations): +429 -123.

## Handover brief for step (c)

Drop (no reader left after (b), check with grep first): SQL `api_energy`, `api_trends_daily`, `span_figures`, `now_trends`, `independence_pct`, `_energy_row`, `_plant_day_energy` (its rule lives in `day_figures`; inline it), `slice_energy`/`slice_coverage` stay (now_figures). Client: app.jsx energy store (`energy`, `onNeedEnergy`, `fetchEnergy`), `fetchTrendDaily`, `withLiveToday` (server sends today's row; keep the after-midnight case working), `dayShares` scaling (flows already capped server-side; keep the rounding and Not measured), `figures.ts` `saved`/`independence` if unused, `fetchDay.totals`. One formatter shared by app and email (`fmtEnergyParts` vs email `kwh()`, `rand()` "R" hard-coded). Card-walk test: every card, today and a past day, shared figures equal. Empty Grid card at phone width shows no 0.0 in its ring. Measure the midnight run (above) and report it.
SOLAR-716 and SOLAR-717 follow; api_history's reply carries `figures` for 717.

## Step (c) built (1 Dec 2026, not released: waits for control's go after billing v0.73.0)

Branch `solar-715-b-one-function`, commits bbda33d9, 62b148d8, 0e4e0c23 (+ this note). Migration 0302 (0301 is billing's), v0.73.1.
- Dropped: `api_energy`, `api_trends_daily`, `span_figures`, `plants.now_trends`, `_erow`, `_energy_row`, `independence_pct`, `_plant_day_energy`. `plants.day_figures` keeps the finished-row rule inline.
- One kWh text: `energyParts` in `supabase/functions/_shared/figures.ts` behind `fmtEnergyParts`, `fmtKwh`, `fmtEnergySmart` and the emails' `kwh()` (emails now show 0.1 kWh from 100 to 999). `figures.ts` `saved`/`independence` gone.
- Client: `/api/energy`, `/api/trends/daily`, `fetchEnergy`, `fetchTrendDaily`, `fetchDay.totals`, the plant store's period cache and `need()`, `dayShares` scaling gone. Equipment kWh pairs keep their units past 1,000 kWh.
- Kept: `withLiveToday` (the bar for a new day in the minute before its first answer). Emails print "R" (South Africa only).
- Not changed, Brynne's call: an empty Where it went card at phone width shows its note without the ring (deliberate since SOLAR-345).
- Tests: `scripts/figure-cards-test.mjs` in `npm test` (32 checks: shared flows equal on Solar/Home/Grid/Sent out, rows add to totals, kWh text, today and a past day). SQL tests moved to `now_figures`, `day_energy`, `period_figures`.
- Sol review: 5 findings, all fixed.

Proof:
- `npm test`, `npm run test:state`, `npm run test:deno`, `node scripts/db-files.mjs`: exit 0.
- `node scripts/solar-715-b-diff.mjs` (1 Dec, 01:40): 45 plants, 2,205 figures, 23 different, the same causes as (b) (30 Nov in year/lifetime; trends re-read with later minutes). The 86 trends hidden by matching-slice coverage, now checked with `slice_coverage`'s own SQL: all 86 hidden by the old code too.
- Lines (not tests, generated, migrations): +78 -360; plus 241 SQL lines dropped with the 8 function files.

Still to do: release (c) after control's go (database + functions + frontend: `npm run release` from the clean clone), live check, the 2 Dec 00:00-00:05 midnight timing (`cron.job_run_details` for `now_due_run`), proof on SOLAR-715, Done.

## Step (c) live (1 Dec 2026, 02:00 SAST)

v0.73.1 (main 7384da93, migration 0302; 0301 is billing's lost-dispute), released from the clean clone after billing v0.73.0. Main merged in (no rebase), 0301 renamed 0302, fresh `supabase db reset`, then `node scripts/db-files.mjs`, `npm test`, `npm run test:state`, `npm run test:deno`: all exit 0. GitHub checks green on 7384da93.

Production after release: migration 0302; the 8 dropped functions absent (0 in pg_proc); 45/45 plants with `answer.figures`; no failed cron run.

Live check (desktop light, phone dark; 538820 and 495944): Live Week/Year/Lifetime (36.1 kWh, 5.01 MWh, Saved R13,4k); Equipment "Stored 18.9 of 25.6 kWh", "In · out since installed 2.96 MWh · 2.36 MWh"; Solar 22 Oct (more than 30 days back) Where it went 5.8 / 8.1 / 1.1 / Not measured 0.2 = its day row; Home on 495944; Grid on 495944 shows the off-grid card (its grid is off on purpose).

One 500 seen: `api_string_health` (Equipment strings), 02:00:29 SAST, a statement timeout in the minute the hourly jobs and a checkpoint run. The only one in 24 h; not touched by SOLAR-715. Reported to control, not acted on.

Empty Where it went at phone width: on SOLAR-700's list for the redesign (control, 1 Dec).

## Handover brief: what is left on SOLAR-715 (written 1 Dec 2026, 02:10 SAST)

1. Midnight timing, 2 Dec 00:00-00:05 SAST (control's condition 2 and 3): read only,
   `select to_char(start_time at time zone 'Africa/Johannesburg','HH24:MI:SS') t, round(extract(epoch from end_time-start_time)*1000) ms, status from cron.job_run_details where command ilike '%now_due_run%' and start_time between '2026-12-01 21:55+00' and '2026-12-01 22:10+00' order by 1`
   with `supabase db query --remote=pmakzojwhouamawgszrc --read-only`. Also check no plant shows yesterday's base with today's slice: every `plants.now.base->>'day'` = `answer->>'day'` after 00:01, and `plants.day_energy` has a 1 Dec row for every plant with 1 Dec minutes. Compare with the (b) numbers above; 500-plant projection: all plants in one zone rebuild base and yesterday's row in the 00:00 run.
2. Put the proof on SOLAR-715 (Plane, workspace brynne98, project Prince Solar): (a), (b), (c) and the midnight numbers, short, Brynne's style. Then move SOLAR-715 to Done and tell control (mcp:7d50e540-f285-4ba7-a246-a33614ed9e0c).
3. Clean up: the local stack solar-715b is stopped (`supabase stop` in the scratchpad stack folder; its docker volumes went with `--no-backup`). Keep this thread's worktree and branch `solar-715-b-one-function` until Brynne says the thread is finished.
Follow-ups (not SOLAR-715): SOLAR-716 (live watts from one source), SOLAR-717 (day graph; api_history already carries `figures`).
