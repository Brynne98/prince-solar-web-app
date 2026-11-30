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
