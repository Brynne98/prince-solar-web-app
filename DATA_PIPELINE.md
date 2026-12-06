# SunSynk Dashboard — Data Pipeline & Audit Handoff

**Purpose.** This document captures the hard-won knowledge about how this dashboard reads, stores, and displays solar-inverter data. It is written for an auditor (human or model) tasked with verifying the data is **read, understood, and displayed correctly**. The owner uses this dashboard to make real-world decisions (battery sizing, grid-charge timing), so **accuracy is the priority**.

> Read §3 ("The five traps") first. Most data bugs in this system come from violating one of those five truths. They were each discovered by a wrong assumption that *looked* right in code but failed a physics check.

---

## 1. System under measurement

- **Location:** South Africa. Timezone **SAST = UTC+2**, no DST. All "local day" boundaries use `Africa/Johannesburg`.
- **Inverters:** 2× SunSynk SunC2 Acure 8 kW, wired **master/slave in parallel**.
  - **Master** SN `2508290475` — has the **grid CT** (current clamp) and the **battery BMS comms** (CAN). Reports real grid energy counters and real `bmsSoc`/`bmsVolt`.
  - **Slave** SN `2512082438` — **no grid CT** (its grid energy counters `etodayFrom`/`etotalFrom` read **0**) and **no battery BMS link** (`bmsSoc`/`bmsVolt` read **0**). It still reports its own *instantaneous* grid/battery **power** from its own sensors.
- **Battery:** 5× Eenovance Mana 5.3 kWh modules = **26.5 kWh nominal**, one **shared bank** (~505 Ah at ~52.5 V). BMS per-module limit ~100 A (trips ~110 A). Charge current configured at **75 A/inverter**.
  - The inverter's configured `capacity = 200 Ah` field is an **installer setting, not the real pack size** — ignore it for energy math. Real usable ≈ 26.5 kWh (verified, see §8).
- **Panels:** ~12.6 kWp, observed peak ~9.7 kW. **Each inverter has its own PV strings.**

---

## 2. Architecture

React in the browser, `.jsx` compiled to `public/build/` by `npm run build` at deploy (SOLAR-131), on Cloudflare Pages. Backend is Supabase: Postgres, pg_cron, and Deno Edge Functions.

```
SunSynk Connect cloud  ──5 realtime endpoints/inverter──┐
(api.sunsynk.net,                                        │
 RSA PKCS#1 login)                                       ▼
                    pg_cron 1/min  → poll               → agg_minute + readings + strings
                    pg_cron 1/min  → history            → agg_minute (source='invhistory'/'plantfeed'),
                                                          inverter_history, plant_energy (SOLAR-686)
                                                           │
  Postgres ────────────────────────────────────────────────┤
   public:  agg_minute (summed plant spine, 1/min)          │
            readings   (per-inverter, 1/min, 30 columns)    │
            strings, plant_energy, app_config               │
   private: auth (SunSynk token), inverters, meta, gaps     ▼
            (NOT exposed to PostgREST)      api_* functions → public/data.jsx → chart/trends/tabs
```

**One acquisition path.** `poll` and `recover` both consume `fetchInverterRaw(sn)` +
`extractReading(inv, raw)` from `_shared/extract.ts` — a single fetch path and a
single field mapping, so they cannot drift apart. (In the monolith these were two
independent implementations that "had to agree"; unified 2026-06-10, and the split
survived the Supabase port intact.)

**Live overview is now a read, not a fetch.** The old `/api/overview` hit all five
SunSynk endpoints per request; `api_overview()` reads the newest logged minute
instead. Up to 60 s staler, and the reason the browser needs no SunSynk credential.

**Credential isolation.** SunSynk username/password exist only as Edge Function
secrets. The derived access token lives in `private.auth`, in a schema PostgREST
does not expose, reachable only through `SECURITY DEFINER` accessors granted to
`service_role`. The publishable key in the public frontend bundle has no route to
any of it — verified by `42501`/`PGRST205` responses, not by assumption.

The 5 per-inverter realtime endpoints (per SN):
```
/api/v1/inverter/grid/{sn}/realtime?sn={sn}          → grid: pac(W,+import), etodayFrom/To, etotalFrom/To, fac, pf
/api/v1/inverter/battery/{sn}/realtime?sn={sn}&lan=en→ battery: power(W,signed), soc, bmsSoc, voltage/bmsVolt, current/bmsCurrent, etodayChg/Dischg
/api/v1/inverter/{sn}/realtime/input                 → pv: pac(W), etoday, etotal, pvIV[] (per-string)
/api/v1/inverter/load/{sn}/realtime?sn={sn}          → load: totalPower(W), dailyUsed, totalUsed  (NOTE: NO 'pac' field)
/api/v1/inverter/{sn}/realtime/output                → output: pac(W), vip[] (per-phase volt/freq)
```
Plant-level history endpoint (used only as fallback, **do not trust for battery/grid** — see §3.2):
```
/api/v1/plant/energy/{plantId}/day?date=YYYY-MM-DD   → series: PV, Battery, SOC, Load, Grid (5-min points)
```

---

## 3. The five traps (read this before auditing anything)

### 3.1 Each inverter measures its OWN quantities; the plant total is the SUM
PV, load, grid, and battery are all measured **per inverter**. Each inverter's readings **balance on their own** (energy in = energy out). The real plant total is `inv1 + inv2`. Verified repeatedly by per-inverter energy balance and the 4am test (§9).

- PV: separate strings → sum is real. ✓
- Load: the parallel pair shares the AC load ~50/50; each reports its half → sum is real. ✓
- Grid: each inverter draws its own grid current → sum is real. ✓
- Battery: shared bank, but each inverter pushes/pulls ~its half and reports that → **sum is real**. ✓

> Counter-intuitive check: at one point both inverters reported *identical* load (621 W = 621 W). That is **balanced 50/50 sharing**, not duplication — the sum (1242 W) is still correct, proven because only the summed value closes the energy balance.

### 3.2 SunSynk's PLANT feed scaling is UNSTABLE — never trust it without calibration
`/api/v1/plant/energy/{plantId}/day` has served this parallel system's series **two different ways**:

- **During the original audit (early June 2026):** Load and PV as the full sum, but **Battery and Grid as a SINGLE inverter (~half)** — its series did not balance (e.g. an 8 kW geyser load next to a 4 kW battery with no sun/grid — impossible). This is what corrupted the backfill (§7.3).
- **As of 2026-06-10:** ALL series come back as the **full plant sum** (verified against logged overlap on multiple days and power levels — battery, grid, load all ratio ≈ 1.0 vs `agg_minute`; the old `×2` would have doubled them).

SunSynk evidently changed the feed server-side. Consequences:

- The day chart still sources from our **own `agg_minute`** (`db.dayAgg()` in `getHistory`) — that hasn't changed and never will.
- Wherever the feed *is* used (gap dot-fill, pre-logging fallback), it is scaled by **empirical calibration** (`calibrateFeedScale`): median of real/feed over buckets where the logger and feed overlap, per series, with grid borrowing battery's scale when grid was inactive. Never a hardcoded multiplier — it auto-adapts if SunSynk flips behavior again.
- **Nothing in this system is "doubled."** An earlier "doubling" theory was wrong then; ironically, a hardcoded ×2 *would* double things today.

### 3.3 Battery sign: ONE internal convention, flipped only at two boundaries
| Place | Convention |
|---|---|
| SunSynk API `battery.power` (raw) | **positive = DISCHARGING** (this firmware; set by `BATTERY_POSITIVE_MEANS='discharging'` in `.env`) |
| **Everything internal** — `readings.batt_w`, `agg_minute.batt_w`, `getInverterSnapshot().battery.signedPower`, Overview totals | **positive = CHARGING**. Normalized in exactly one place: `extractReading()` (`battSigned = -raw`). |
| `getHistory()` chart series `"Battery"` | **negative = charging** (legacy SunSynk/chart convention) — the ONLY remaining flip, applied at the emit boundary (`-batt_w`) |

The raw firmware convention survives only in the stored `readings.batt_power_w` column (kept for audit) and the raw gzip payloads. Grid sign is consistent everywhere: **positive = import, negative = export.**

A correct row therefore satisfies: **`batt_w > 0` ⟺ SOC rising** (charging). Any row violating this is a sign bug (this is exactly how the backfill corruption was caught — see §7).

### 3.4 Energy COUNTERS are gap-immune; power INTEGRALS are not
The inverters integrate `etoday*`/`etotal*` (kWh) continuously on their own hardware. Polling only *samples* them. So:
- **Energy over any window = counter(end) − counter(start)** is exact **even if the laptop slept** through the middle. Verified across a 3.6 h gap: counters recovered PV 6.5 / load 0.4 / battChg 6.2 kWh with zero power samples logged.
- **Integrating per-minute power** (`Σ W·dt`) **under-counts whenever there is a gap** (the laptop sleeps and the poller misses minutes). ~Half the days currently have gaps.
- Per-inverter PV/load/battery counters: each reports its own → **sum = real, gap-free**.
- **Grid counter exception:** the slave's grid counter reads 0 (no CT), so summing counters gives **master-only (~half)**. Grid energy cannot be made exact from counters; best gap-free estimate is `2 × master`. The live integral counts both but is gap-sensitive.

### 3.5 `localtime` and day boundaries are SAST
Daily grouping and today-calcs are anchored to `Africa/Johannesburg`, not the caller's timezone. In Postgres this is the `local_day(ts)` / `local_hour(ts)` / `local_ts(ts)` helpers — `IMMUTABLE`, so `agg_minute_day_idx` can be built on `local_day(ts)`. The legacy SQLite path used `strftime(..., 'unixepoch', 'localtime')`, which depended on the *host* timezone; pinning the zone explicitly was part of the port, and is why the two agree. An auditor in another timezone must account for this when spot-checking "today".

---

## 4. Field mapping (what each stored column comes from)

`extractReading()` is the single mapping (the snapshot consumes it too). `pick(obj, ...keys)` = first non-null key; power fields go through `powerField()` (see footgun note below).

| Stored (readings) | Source field(s) | Notes |
|---|---|---|
| `pv_w` | `input.pac` \|\| `solarPower` \|\| `sumVip(input)` | W |
| `grid_w` | `grid.pac` \|\| `sumVip(grid)` | W, **+import / −export** |
| `load_w` | `load.pac` \|\| `load.totalPower` \|\| `sumVip(load)` | load has **no `pac`** → uses `totalPower`. (`totalUsed` was removed from this chain — it's a **kWh counter**, not power.) |
| `batt_power_w` | `battery.power` (raw) | +discharge (firmware) |
| `batt_w` | `−battery.power` | **normalized +charge** |
| `batt_soc` | `battery.soc` \|\| `bmsSoc` | % |
| `batt_voltage_v`/`_current_a`/`_temp_c` | `voltage`/`current`/`temp` \|\| `bms*` | temp may contain junk (e.g. −100) → filter on read |
| `pv_today_kwh` / `pv_total_kwh` | `input.etoday` / `etotal` | per-inverter cumulative |
| `grid_import_today_kwh` etc. | `grid.etodayFrom/To`, `etotalFrom/To` | **slave = 0** |
| `batt_chg_today_kwh` etc. | `battery.etodayChg/Dischg`, `etotal*` | per-inverter cumulative |
| `load_today_kwh` / `load_total_kwh` | `load.dailyUsed` / `totalUsed` | per-inverter |

`agg_minute` (the summed plant spine, `collectAndLog` ~L869):
- `pv_w/load_w/batt_w/grid_w` = **Σ over inverters** of the readings field.
- `soc` = **average** of the inverters' `batt_soc` (rounded). (Fine for a shared/balanced bank; note it's an average, not a sum.)

> **Footgun (FIXED 2026-06-10):** the old `|| sumVip(...)` fallbacks fired when the primary field was **falsy including legitimate 0**. Power fields now use `powerField()`, which falls back to `sumVip` only when the primary field is absent (`null`/`undefined`/`''`) — a real 0 W stays 0.

---

## 5. Storage

Supabase Postgres. `public`: `agg_minute` (1/min summed, with `source` provenance column), `readings` (1/min per-inverter, PK `(ts,sn)`, 30 columns), `strings`, `plant_energy` (cached plant kWh totals), `app_config` (solar-model constants). `private`, not exposed to PostgREST: `auth` (SunSynk token), `inverters`, `meta`, `gaps` (logger-offline windows). The chart reads `agg_minute` via `q_day_agg(date)` (5-min buckets, `AVG` per bucket), re-gridded by `api_history` onto the full 5-min day with `null` for missing buckets.

- The `poll` Edge Function writes `readings` + `strings` + `agg_minute` together every minute, stamping `agg_minute.source = 'poller'`. Provenance is explicit in the row, not inferred by joining against `readings`. Since migration `0030` the whole minute for an account goes through one `poll_commit()` call, so it lands in a single transaction (readings and strings last-write-wins, `agg_minute` first-write-wins, the logger-offline gap recorded in the same statement). The cron job fans `poll` out into shards of ~10 accounts (`private.poll_shards()`), each invocation staggered 0/10/20 s into the minute so the fleet does not hit SunSynk at second zero; an account always hashes to the same shard. Since `0031` the inverter and plant lists are re-read from SunSynk only on minutes divisible by 10 and served from `private.inverters` + `private.meta` (`inverters_cached()`) in between, and every `readings` row carries `device_time`, the inverter's own upload timestamp from `pvIV[0].time` — the field that separates a fresh sample from a repeat of the previous one (the slave uploads every 5 minutes). Each poll response reports `apiCalls` and `listRefreshed` per account so the request budget is measurable from the cron log.
- **Backfill code is DELETED** (2026-06-10; it had been disabled-but-present). It used to seed `agg_minute` from the plant feed (§3.2) → half values + inverted battery sign, and re-filled poller gaps on every restart. See §7. The poller is the only writer of `source='poller'` rows.
- **Gap tracking:** when a poll lands > 90 s after the previous row, the offline window is recorded in `private.gaps` (historical gaps were seeded once from `agg_minute` timestamp jumps). Today's holes reach the day chart through the plant's answer (`gaps`, D5).
- **Cloud gap recovery:** logger-offline minutes are banked from SunSynk's cloud into `agg_minute`. Since `0034` the first source is per-inverter minute history (`_shared/invhistory.ts`, five `…/day` calls per inverter per day: SoC, grid, load direct, PV = Σ V×I, battery by balance; since SOLAR-787 the web host's P-bat where every inverter has it, else the balance marked `batt_calc`), summed across the plant and tagged `source='invhistory'`; the plant feed below fills only what history could not. Recovery never reaches before a plant's first logged minute — a new user's history starts when they connect. Plant-feed rows are tagged `source='plantfeed'` (calibrated per §3.2, `ON CONFLICT DO NOTHING` so a poller row always wins, live edge of 10 min left to the poller). Runs every 6 h. Reversible: `DELETE FROM agg_minute WHERE source='plantfeed'`. Recovered minutes are first-class history for metrics, render DOTTED in the chart, and are EXCLUDED from the §9 integrity audit (they're estimates, not pipeline measurements). First sweep recovered all 1,547 missing minutes; recovered-day PV integrals then matched the hardware counters within ~1% (§9E).
  - **Changed in the Supabase port:** `recover` sweeps a rolling 14-day window rather than all history, because the cloud only retains ~1–2 weeks — scanning 60+ days spent API calls on days that can never return data. Days outside the window are reported in the response as `notScanned` rather than silently skipped. The opportunistic "recover when a day with holes is viewed" path is also gone: reads are now pure Postgres functions with no side effects, so recovery happens only on its schedule.
- Local logging started **2026-05-30 16:44 SAST**. Earlier days are not stored; `api_day` returns `approx: true` and no points for them, and the day picker's lower bound comes from `api_history_earliest`.
- **Not migrated from SQLite:** the `raw` table (gzipped full payloads). It was 46 MB of the old 96 MB file, had no consumer, and was a place account identifiers could hide. `api_db_stats` therefore reports its counters as 0.

---

## 6. Display layer (`public/`)

- `data.jsx` — API→UI mapping. `aggregate()` builds the Overview totals: `pvToday`/`battChgToday`/`battDischgToday`/`loadToday` are **summed** from per-inverter counters (gap-free ✓). `gridFromToday` comes from the server's `todayGridImport`, which is now computed from the logger (see §7, item 2).
- `chart.jsx` — day chart + drag-to-total range select. Consumes `getHistory` series (a full 5-min grid; `null` = no data anywhere, `est:true` = cloud-recovered bucket, §5). All data renders uniformly (owner preference — no dotted/shaded styling); provenance shows via one badge ("Xm missing" = `gapMinutes + recoveredMinutes`, i.e. everything the local logger missed whether or not the cloud recovered it), the hover tooltip ("≈ SunSynk estimate"), and the `est` flag in the API. Lines/fills break only at `null` buckets. Totals/range include recovered minutes (they're history, tagged). Battery shown with **negative = charging** (§3.3). Shows "≈ estimated" badge when `dayData.approx`. **No dotted reference line:** the clear-sky model was replaced by "best recent output" (0051), itself removed on 2026-09-14 (0052); the smooth replacement is planned in `BEST_DAY_CURVE.md`. No kWh was ever derived from it (curtailed solar stays unmeasurable).
- `trends.jsx` — battery (per-segment usage split via `segmentPower`, energy-scaled bars by source) + energy cards. Integrates `agg_minute` → gap-sensitive, but gaps are now cloud-recovered (§5). **Removed 2026-06:** the "wasted/surplus solar" feature and the overnight "battery at midnight" phase card (`overnightModel`/`/api/overnight`) — unmeasurable estimates / obsoleted by the grid-backstop floor. The honest replacements: the per-segment battery/grid split (kWh, energy-scaled bars with a chart-style hover tooltip showing each source's % of the segment) + the banner's "hours at full" (a measured curtailment signal).- `tabs.jsx` — Live tab; `BatteryBalanceBanner` polls `/api/balance` (per-inverter SOC/voltage spread = desync monitor).

---

## 7. Bugs found & fixed (audit history — already addressed)

1. **Day chart used the plant feed** → battery/grid at half, didn't balance. **Fixed:** `getHistory` now builds from `agg_minute` (`db.dayAgg`), with sign flip `Battery = -batt_w`. Plant feed kept only as `approx` fallback for pre-logging days.
2. **Overview "imported today" under-counted grid** — it summed per-inverter `todayImport`, but the slave reads 0. **Fixed:** `gridTodayFromLog()` integrates today's `agg_minute.grid_w` (counts both inverters). *Caveat:* this is gap-sensitive (the only daily tile that is).
3. **Backfill corruption.** `backfillDay` seeded `agg_minute` from the plant feed → battery **sign-inverted** (negative while SOC rising) and **half** grid/battery; it also re-filled poller gap-minutes on every restart. **Fixed:** disabled `backfillRecent()`; defensively corrected `backfillDay` battery sign (`-at('batt')`); **deleted 1,666 corrupt backfill-only rows** (backup at `data/sunsynk.db.bak-pre-cleanup`). Post-cleanup every day balances to ~80–115 W (was 2,000–4,700 W on seed days).
4. **`load_w` footgun** — fallback chain included `totalUsed` (a kWh counter). **Fixed:** removed; chain is now power-only (`pac`, `totalPower`).
5. **`data.jsx` day-totals battery sign** was backwards. **Fixed.**
6. **Orphaned geyser code** removed (`analyzeGeyserWindow`, `geyserReport`, `/api/trends/geyser`, `fetchGeyser`). The overnight model's "geyser→dawn" phase is unrelated and **kept**.
7. *(2026-06-10)* **Acquisition paths unified** — `getInverterSnapshot` now consumes `extractReading` via shared `fetchInverterRaw`; the field mapping exists once (§2).
8. *(2026-06-10)* **Battery sign collapsed to one internal convention** (+ = charging, normalized only in `extractReading`; chart flip only at `getHistory`). `snapshot.battery.signedPower` changed meaning from raw to normalized — no frontend consumer used it signed (§3.3).
9. *(2026-06-10)* **Backfill code deleted** (`backfillDay`/`backfillRecent`/`insertAggMany`) — it was disabled but one uncomment away from re-corrupting history.
10. *(2026-06-10)* **`|| sumVip` falsy-zero footgun fixed** with `powerField()` (§4).
11. *(2026-06-10)* **Gaps made visible** — `getHistory` emits a full 5-min grid with `null` buckets + `gapMinutes`; the chart breaks lines, shades gaps, shows a "missing" badge. (Previously the time axis silently compressed and lines were drawn across gaps — x-tick labels were also misplaced on gappy days.)
12. *(2026-06-10)* **Surplus per-day weighting fixed** — was `Σgap × 24/N` (over-scales gappy days); now integrates real sample spacing capped at 10 min. *(Superseded — the whole surplus feature was removed 2026-06; see §6.)*
13. *(2026-06-10)* **§9A/§9B automated** — `db.integrityReport()`, `/api/integrity`, nightly server check, `npm run check` CLI.
14. *(2026-06-10)* **Gap dot-fill added + feed scale instability discovered.** Logger-offline windows are now dot-filled in the chart from SunSynk's cloud feed. Validating the fill revealed the plant feed NOW serves full-sum battery/grid (it served ~half during the original audit — §3.2 rewritten). All feed use goes through empirical per-series calibration instead of any hardcoded multiplier.
15. *(2026-06-10)* **Cloud gap recovery.** Missing minutes are banked into `agg_minute` as `source='plantfeed'` (§5) — all 1,547 historical gap minutes recovered, verified against counters (~1%). Recovered rows are first-class for metrics, dotted in the chart, excluded from the integrity audit.

---

## 8. Known residual issues (verify / decide)

1. **Data gaps when the laptop sleeps** (owner runs it on a laptop, not 24/7). LARGELY MITIGATED (2026-06-10) by cloud gap recovery (§5): past gaps are back-filled from SunSynk's feed within ~6 h, so integral metrics (overnight kWh, per-segment usage, grid-today, range totals) now see a continuous series. Residual exposure: (a) recovered minutes are calibrated 5-min estimates, not 1-min measurements — per-inverter `readings` detail for those minutes is gone forever; (b) a gap only survives permanently if the laptop stays off longer than the cloud's retention (~1–2 weeks). Running 24/7 (launchd + `pmset -c disablesleep 1`) remains the complete answer.
2. **Grid energy can never be made exact** while the slave CT is absent: counters give master-only (~half); `2×master` is the best gap-free estimate; the integral counts both but was gap-sensitive (now self-healing via cloud recovery). **DECIDED 2026-06-10:** the grid-today tile stays integral-based (accurate to ~1% with recovery; the counter isn't more accurate, just differently uncertain). Instead, the integrity report cross-checks integral vs `2×master etotalFrom delta` on every import day and flags `grid-xcheck` at >15% divergence — continuously re-validating the 50/50 sharing assumption.
   - **`2×master` VALIDATED 2026-06-10** against the both-inverter integral on the only two days with real import: 2026-06-03 (gap-free): 11.2 vs 10.96 kWh (+2%); 2026-06-05: 23.2 vs 23.26 kWh (−0.3%). The ~50/50 sharing holds for grid draw. (Small sample — only two import days so far; re-check as more accumulate.)
   - **Counter trap found during validation:** the master's *daily* counter `etodayFrom` resets shortly *after* midnight, not at it — the first poll(s) of a new day can still carry yesterday's value (e.g. 5.5 kWh at 00:0x on 06-04). For day-bucketed math use **lifetime `etotalFrom` deltas**, never `MAX(etodayFrom)` per day.
3. **`agg_minute.soc` is an average** of the two inverters' SOC, not a sum — correct for a shared bank, but note it.
4. **Yesterday read as a four-hour stub between midnight and 04:15** — FIXED 2026-09-19 by migration `0058_finished_day_rows.sql`. `plant_energy` day rows come from SunSynk's plant feed via `sync-plant-energy`, on a single daily cron at `15 2 * * *` = **04:15 SAST** (`supabase/migrations/0009_schedule.sql:59`). That run writes the *current* day as a partial: at 04:15 it is four hours of overnight load and no sun. Nothing overwrites it until the next run, 24 h later.
   - `api_trends_daily` computes **today** live from `agg_minute` (migration 0013) but reads `plant_energy` for every `period < today`. So from local midnight until 04:15, the Solar tab's 30-day bar chart shows *yesterday* as that stub — a near-zero bar, which reads as a missing bar.
   - Measured on plant 538820: `plant_energy` 2026-09-18 = `pv 0, load 3, imp 0`, `synced_at 2026-09-18 02:15 UTC`; `agg_minute` for the same day = 1440 minutes, `pv 20.0, load 32.9, imp 24.1`. The minute data was complete and correct the whole time.
   - **`api_energy` is worse**: its week and month buckets sum `plant_energy` day rows with no `agg_minute` branch at all, so **This week** and **This month** carry the stub for yesterday *and* miss today's generation entirely, all day, until the 04:15 sync.
   - **The fix (0058):** a cached day counts as finished only when its `synced_at` is past the end of that day in the plant's zone (and its `pv` series is not null). Days without a finished row come from `agg_minute`. One helper, `public._plant_day_energy(plant, from, to)`, holds the rule, and all three readers call it — `api_trends_daily`, `api_energy` (week/month; year and lifetime stay on month buckets), and `api_trends_compare` (both sides of every pair). It is the same flip 0013 made for today, delayed until the vendor row exists instead of flipping to a stub, so a day's source changes once and in one direction.
   - **Rejected:** "prefer `agg_minute` for any day with ≥1400 of 1440 minutes" (Grok and Fable both, 2026-09-19). A gappy day *plus* a stub row falls back to the stub, under-reporting worse than the gaps; and a day's source would flip weeks later when `recover` fills a hole, moving old bars and drifting the week total.
   - Accepted, unchanged from 0013: at 04:15 a day steps as it moves from our integral to the vendor total — the cache scales grid by `q_grid_feed_scale` where `agg_minute` sums each inverter's measured watts, so ~1% on pv/load and more on import/export. Today's bar already does this at midnight.
   - Also fixed by the same change: `api_energy`'s week and month now include today at all, and the compare arrows no longer droop for four hours.
   - It self-corrected every morning at 04:15 and returned every midnight, which is why it went unnoticed for so long: the numbers were right whenever anyone normally looked.

*(Resolved since the last audit: two-sign-convention fragility → collapsed to one internal convention (§3.3); `|| sumVip` falsy-zero footgun → `powerField()` (§4).)*

---

## 9. Validation playbook (physics, not code-reading)

> **§9A and §9B are now automated:** `npm run check` (CLI, exits non-zero on a flagged day), `GET /api/integrity`, and a nightly in-server run that logs flagged days. The manual SQL below remains the reference for diagnosis.

Run these against `./data/sunsynk.db`. **`batt_w > 0 = charging`, `grid_w > 0 = import`.** Expect conversion losses, so "balanced" means residual ≲ ~150 W (instantaneous) or within a few % (daily).

**A. Per-row energy balance** (the master check):
```
in  = pv_w + max(0, grid_w) + max(0, -batt_w)      // sources: solar, grid import, battery discharge
out = load_w + max(0, -grid_w) + max(0, batt_w)     // sinks: house, grid export, battery charge
residual = in - out   // should be small; large = sign error, half-value, or unit bug
```
Bucket residual by day. Backfill/seed corruption shows up as multi-kW residuals on specific days.

**B. Battery sign vs SOC:** for consecutive rows with `|batt_w|>300` and SOC changing, `batt_w>0` must coincide with SOC rising. Disagreement = inverted sign (the backfill bug signature).

**C. Capacity coulomb-count** (must use a **gap-free** night, else it's confounded): over a clean overnight discharge, `battery_discharge_kWh / SOC_drop% × 100 ≈ 26.5 kWh`. (Jun 7, full data: 46% = 12.18 kWh → 26.5 ✓. Gappy nights gave 4 kWh nonsense — that's the gap, not capacity.)

**D. Per-inverter internal balance:** at night (pv=0, grid≈0), each inverter's `load_w ≈ −batt_w` (it serves its load from its own battery). Confirms per-inverter measurement (§3.1).

**E. Counter vs integral cross-check:** on a **no-gap** day, `Σ(agg_minute power · dt)` should match the per-inverter **counter delta** (`etoday` end − start, summed). Divergence on gappy days quantifies the gap loss.

**F. The 4am geyser test:** find a pre-dawn geyser run (no sun, no grid). `load_w` must equal `−batt_w` (battery discharge). If the chart shows load ≫ battery, the battery series is being under-reported (the original plant-feed bug).

**G. Ground-truth cross-checks vs SunSynk's own app:** the app's **energy/stats tiles** (kWh) are trustworthy per-inverter; its **power-flow graph doubles/halves** for parallel systems, so it disagrees with its own meter — trust the meter, not the graph.

---

## 10. Ground-truth values for THIS system (sanity anchors)

- Battery usable capacity ≈ **26.5 kWh** (~505 Ah @ ~52.5 V).
- Master SN `2508290475`: real grid meter (`todayImport` non-zero, `totalImport` grows). Slave SN `2512082438`: `todayImport`/`totalImport`/`bmsSoc`/`bmsVolt` = **0**.
- A correct full day roughly balances: `PV + grid_import + batt_discharge ≈ load + grid_export + batt_charge` (± conversion loss). Example clean day: PV ~39, load ~37, grid_import ~9, batt chg ~29 / dis ~19 kWh.
- Panels peak ~9.7 kW; battery charge capped ~75 A/inverter.
- Logging window: **2026-05-30 16:44 SAST → present**; earlier days = live `approx` fallback only.

---

## 11. Suggested audit order

1. `npm run check` (= §9A + §9B + gap report) → confirm every day balances (post-cleanup it should; if not, new corruption).
2. Run §9C on a no-gap night → confirm ~26.5 kWh.
3. Trace one value end-to-end: raw endpoint → `extractReading` → `agg_minute` → `getHistory` → `chart.jsx` rangeSummary, watching the **battery sign flip** at `getHistory` and the **grid/battery summing**.
4. Confirm `getHistory` never serves the plant feed for a day that has `agg_minute` data (the plant feed is fallback-only), and that missing buckets arrive as `null` (not 0) with a correct `gapMinutes`.
5. Review §8 residuals and decide which to fix.

---

## 12. Polling budget (Sep 2026)

Folded in from the polling handoff of 5 Sep 2026. The minute logger is the only thing
that scales with customers and SunSynk's API is the ceiling. SunSynk's written position
(email, Sep 2026): "one poll per minute per inverter is fine." Whether five endpoint
calls count as one poll was not clarified; per-minute polling is treated as approved
and the five-call fan-out as the thing to shrink.

### What is in production

| Change | Where | Effect |
|---|---|---|
| Sharded poll fan-out; each account's minute in one transaction | `0030`, `poll/index.ts`, `poll_commit()` | scales past ~15 accounts; no half-written minutes |
| Retry 429 (and 403 only when the gateway says throttled) | `_shared/sunsynk.ts` `apiGet` | a burst no longer loses the minute |
| Inverter + plant lists from cache (inverters every 10 min, plants hourly) | `0031`, `inverters_cached()`, `syncPlants()` | new plants appear on their own; plant detail only for plants with no `plant_config` row |
| `readings.device_time` — the inverter's own upload timestamp | `0031`, `extractReading` | the freshness signal |
| Freshness gate | `0032`, `fetchInverter()` / `readingRow()` | `input` first; if `pvIV[0].time` equals the last row's `device_time`, skip the other four calls and store the last row again under the new `ts` with `carried = true`. Guard rails: never on a refresh minute, never after an outage row (relay `0` / mains < 100 V), never past 5 carried rows in a row, never when the last device_time is unknown or `input` failed. Carried inverters send no meta row so battery capacity is not zeroed. |
| Endpoint tiering | `0033`, `wantEndpoints()` / `readingRow()` | battery + grid + load every fresh minute (load was every 300 s until SOLAR-40; `pv + grid − batt` is only the fallback when the load call fails); `output` when ≥ 600 s old, every minute while the grid is down |
| Recover from inverter history | `0034`, `_shared/invhistory.ts`, `history/index.ts` | see §5. The `?dry=1&plant=&day=` dry run (error vs poller rows) was removed with the plant minutes (SOLAR-790 plan 3b) |
| Storage | `0035`, `0067`, `0081` | `readings` and `strings` are range partitions on `ts`, one per UTC day since `0081` (monthly before). `private.ensure_partitions(14)` daily 03:00 keeps 14 days ahead. The weekly `downsample_strings(90)` job was removed in `0067`: it thinned the same partitions `drop_old_partitions` dropped 30 minutes later, and never finished a run. |
| Retention | `0070`, `0081`, `0082` | `call private.rollup_old_days(31)` every 5 minutes 05:00-07:55 UTC summarises each `readings`/`strings` day partition older than 31 days into `readings_5m`/`strings_5m` (avg/min/max per 5 minutes, counts, last counters) in slices of a few 5-minute buckets, one commit each, progress in `private.rollup_progress`; once a day is done it is dropped, logged in `private.partitions_dropped` (SOLAR-651, 0266). A run stops after 60 s and the next carries on; history deletes and the battery sign check share its lock key (8, 651). Full detail lasts 31 days, like `inverter_history` (`q_prune_inverter_history`, every 6 h via recover) and `agg_minute` (no longer written or rolled up since SOLAR-790 plan 3b; the plant feed's minutes are in `plants.feed_minute`, kept 8 days); the 5-minute rows are kept forever. Was 61 days (SOLAR-99, 0081), cut to 31 to stay under the free plan's 500 MB (SOLAR-101); 0070's whole-month rollup kept 60-91 days. |

Measured on the owner's 2-inverter account: 10 calls/min → **4.88** after all of the
above. Dry-run error of history recovery on 3 Sep: median pv 23 W, load 11 W, batt 58 W,
grid 2 W, SoC 0.

### Facts the design rests on (measured; probes in `API.md`)

- Five per-inverter endpoints, no overlap: `input` → PV + per-string V/I/W; `battery` →
  battery power, SoC, V, A, temp, kWh counters; `grid` → grid power, freq, PF, mains
  voltage, relay status (the outage signal); `load` → load power + counters; `output` →
  inverter output power, voltage (far side of the relay), freq.
- The minute spine (`agg_minute`) needs input, battery, grid and load. Output only
  matters across an open relay.
- Per-inverter energy balance holds to ~100 W: `load ≈ pv + grid − batt`.
- Outage detection (`q_grid_present`, alerts `0016`–`0019`) uses 2–3 minute debounce
  windows on grid voltage/relay. Grid must stay at one minute.
- Datalogger cadence differs per inverter: master ~67 s, slave every 5 minutes.
  `device_time` only advances on an upload.
- The official host (`openapi.sunsynk.net`) has no `/flow` endpoint. Do not design
  around a one-call spine.
- Per-inverter minute history on the official host goes back 2+ months: battery `soc`;
  grid `pac,fac`; load `pac`; input string V/I; output `pac,fac,vac1,iac1`. Missing:
  battery power/V/A/temp, grid voltage, relay, kWh counters. One call per day per
  endpoint (`date`/`edate` do not span days); `column` takes one token, so V and I
  are two calls. Labels come back as `v-pv-1`, `i-pv-1`, `p-grid`, `p-load`, `soc`.
- Storage: raw `readings`/`strings` are dropped after 90 days (`0036`); what accumulates is `agg_minute` at ~110 MB per plant per year.

### Leave alone

- The per-minute cadence for `input`, `battery`, `grid` on any inverter whose logger
  uploads that often. The premise is minute-resolution history.
- `agg_minute` first-write-wins and `readings` last-write-wins in `poll_commit`.
- The 0/10/20 s shard stagger in `0030`.
- Any platform move. Analysed 5 Sep 2026: the workload is SQL time-series; Supabase
  Pro is not a limit anywhere near the SunSynk ceiling.

### Working on the poller (what tripped us up)

- Production SQL: `supabase db query --linked "<one statement>"` or `-f file`. One
  statement per call; a file whose first line starts with `--` must go via `-f`.
- Local: `supabase start` then `supabase db reset --local`. Multi-statement test
  scripts: `docker exec -i supabase_db_sunsynk-dashboard psql -U postgres -d postgres -v ON_ERROR_STOP=1 < file`.
- Type-check without a local Deno: `npx --yes deno@2 check --node-modules-dir=auto <entrypoints>`.
- Deploy order when a function needs a new RPC: `supabase db push` **then**
  `supabase functions deploy poll`. The minute between the two is still at risk: make a
  new column nullable, or default it in SQL, so the old poller keeps landing rows.
- Live check after any poll deploy: last rows of `net._http_response` (status 200,
  `results[0].apiCalls`), `private.gaps` empty for the deploy window,
  `api_health()->>'stale' = 'false'`.
- Verification pattern: `scripts/sql/verify-00NN.sql`, a single `do $$` block that
  `raise exception`s on any failed criterion, run with `supabase db query --linked -f`.
  `scripts/verify.sh <sql>` wraps it (its before/after `api_alerts_due()` hash went with
  that function in 0267).
- App key/secret exist only as Supabase secrets. To probe the official API, deploy a
  throwaway gated function and delete it afterwards; never print or commit the key.

---

## 13. Alerts

Folded in from the alerts handoff of 18 Aug 2026. Detection lives here, in
`api_alerts_due()`. Nothing sends alerts yet: a sender has to be built.

- **Detection in SQL.** No thresholds in TypeScript.

### 13.1 Overheat — not built yet, notes for when it is

Inverter temperature exists only in SunSynk's per-inverter `output/day` history
(`igbt_temp` → AC TEMP, `dc_temp` → DC TEMP; API.md, survey 13 Sep 2026). None of
the realtime endpoints on the official key report it, so an overheat alert cannot
ride the minute poll the way the grid and battery alerts do.

- **Source:** `inverter_history` (0045/0046), every device sample per inverter, written
  by `recover`. Today is refetched every run; the past is a watermark walk.
- **Latency bound:** the recover schedule (6 h) + the device's upload cadence (up to
  5 min on the 5-minute loggers) + the cloud's own delay, and longer whenever the
  gateway is timing out. Worst case, not typical. An alert would want its own
  hourly (or 15-minute) `output/day?column=dc_temp,igbt_temp` call per inverter —
  one cheap call each — rather than waiting on recover.
- **Threshold:** unknown yet. Observed 12 Sep 2026: AC TEMP 38–65 °C across five
  inverters on a normal day, peaking with output. Pick from a few weeks of
  `inverter_history` before setting one; a derate warning around 70 °C is the usual
  starting point for these units, not a fact we have measured.
- **Sensor absent:** the parents' three inverters report DC TEMP as a constant 25 °C.
  Detect a flat series (min = max over the day) and ignore it, as `api_inverter_temps`
  already flags with `dcFlat` (now `api_inverter_history`).
- **Shape:** the same `api_alerts_due()` contract — detection in SQL, event_key per
  (sn, day), debounce on two consecutive hot buckets so one spike does not page.

- **Dedup is `event_key`.** A sender keeps a unique index on it. An `event_key` encodes which occurrence fired
  (`soc_low:2026-08-18T19:40`); a repeat is a duplicate-key no-op.
- `api_alerts_due()` returns `(kind, event_key, severity, title, body, value)`; execute
  granted to `service_role` only. The `alerts-due` function served it over HTTP behind a
  shared bearer token until SOLAR-645 step 7 removed it (no caller); `api_alerts_due()` itself
  went in 0267 (SOLAR-660). Alerts go out through `msg.outbox` (notify-email, notify-push).
- Kinds: `logger_stale`, `bank_drift`, `batt_hot`, `soc_overnight`, `string_dead`,
  `grid_down` / `grid_back`. Migrations `0016`–`0019`, `0021`, `0029`. Debounce and
  hysteresis (fire below 20% SoC, re-arm above 30%) are in SQL.
- Grid alerts depend on the unresolved grid-presence question in `FEATURES.md`.

---

*Maintained alongside the code. If you change sign conventions, summing, or the chart data source, update §3 and §4 — those are the load-bearing facts.*
