# SunSynk Connect API — Reference

What the **SunSynk Connect cloud API** (`https://api.sunsynk.net`) exposes, as
observed against this account's hardware (two inverters, single battery bank each).
This is the unofficial web/app API — the same endpoints the SunSynk Connect web
app uses — *not* the official signed OpenAPI at `openapi.sunsynk.net`.

> Field names and shapes vary by firmware. Values below are real samples captured
> on 2026-05-29; treat them as illustrative, not guaranteed.

---

## Authentication

> ⚠️ The old plaintext login (`POST /oauth/token`) was removed by SunSynk and now
> 404s. The current flow (implemented in
> `supabase/functions/_shared/sunsynk.ts` → `login()`) is:

1. **Fetch RSA public key**
   `GET /anonymous/publicKey?nonce={ms}&source=sunsynk&sign={md5}`
   where `sign = md5("nonce={nonce}&source=sunsynkPOWER_VIEW")`.
   Returns base64 DER (SPKI) public key in `data`.
2. **RSA-encrypt the password** with that key using **PKCS#1 v1.5** padding, then base64.
3. **Log in**
   `POST /oauth/token/new` with JSON:
   ```json
   {
     "username": "...",
     "password": "<rsa-encrypted, base64>",
     "grant_type": "password",
     "client_id": "csp-web",
     "source": "sunsynk",
     "nonce": <ms>,
     "sign": "md5(\"nonce={nonce}&source=sunsynk\" + rawKey.slice(0,10))"
   }
   ```
   Returns `data.access_token` (+ `refresh_token`, `expires_in`). Pass the token
   as `Authorization: Bearer <token>` on all subsequent calls; on `401`, re-login.

---

## This app's read API (Postgres functions)

Every endpoint is a Postgres function called over PostgREST:

```
POST /rest/v1/rpc/<name>
  apikey: <publishable key>
  Authorization: Bearer <user session JWT>
  {"p_days": 14}
```

Except for the public version probe, EXECUTE is granted to `authenticated` only, so a signed-in session is required —
the publishable key alone gets `42501 permission denied`. The JSON shapes are
unchanged from the original Express routes, which is why `public/data.jsx` only
needed its transport swapped.

| RPC | Params | Returns |
|-----|--------|---------|
| `api_meta` | — | Public version gate {api:1,min_app:"0.1.0",native_startup:1}. Compare numeric components. An unavailable probe is not proof of a mandatory update. |
| `api_native_startup` | — | Authenticated POST only when `api_meta.native_startup === 1`. Returns unchanged `profile` (api_me), `account` (api_account_state), `states` (api_plant_states), `selected` (ID or null), `overview` (api_overview for the readable selection) and `today` (its local YYYY-MM-DD). Both latter fields are null without a readable selection. Prefer active owned lastPlant, first active owned, first owned, then first view confirmed by both lists. Ignore conflicting ownership. No graph. Errors confer no access. |
| `api_overview` | — | The plant's answer (`plants.now`: state words, live watts and charge in `state.live`, today's figures), config, History's progress. No per-inverter rows since SOLAR-716 |
| `api_equipment` | — | Equipment's list `{ inverters, battery }`: each inverter's newest row with its strings (SOLAR-716); battery modules, packs, Ah, the hottest pack, a sensor not reading (SOLAR-802) |
| `api_inverters` | — | api_equipment's inverters, for an app opened before SOLAR-802 |
| `api_day` | `p_date` | One day's graph (defaults to today), SOLAR-717: `pv`, `load`, `batt` (+ = the house is using it), `grid`, `soc`, one value a 5-minute slot from 00:00 (288 for a past day, today's up to its newest slot), `null` where nothing was read; `est` the slots only the cloud filled (`source='plantfeed'`); `peak` the top minute per series (`{w, time}`, earliest of equals); `figures` a past day's row (`plants.day_energy`), null today; `approx: true` and no arrays when the day has no readings. The browser keeps a past day until the answer's `dayRev` changes |
| `api_history_earliest` | — | `{ earliest }` — first day with data (≈ commission date); lower bound for the day picker |
| `api_energy` | `p_period` | `week` / `month` / `year` / `lifetime` kWh rows from the cached plant totals |
| `api_trends_by_hour` | `p_days` | `{ days, hours }`: one row per quarter hour, `hour / minute / soc / days`, the median of the last whole days' mean charge in it (at most 7; SOLAR-905). Live's "usually N%" |
| `api_trends_daily` | `p_days` | Last N days of plant kWh totals. Previous days come from the `plant_energy` cache; **today is computed live from `agg_minute`**, since the cache only refreshes on the daily cron (see migration 0013 for the source-mixing caveat). The `expected` column went with the forecast in 0074 (SOLAR-64) |
| `api_trends_compare` | — | Period-over-period totals, each compared against the same elapsed slice of the previous period |

Internal `q_*` primitives (the equivalent of the old `db.js` exports) are
`service_role`-only except for the read-only ones the `api_*` wrappers call.

**Not exposed:** the old `GET /api/debug/:sn` raw passthrough. It proxies live to
SunSynk, so publishing it would let anyone burn the account's API quota. It still
exists in `server.js` for local field discovery.

Physics auditing (`integrityReport`, DATA_PIPELINE.md §9A/§9B) has no RPC — it is a
CLI concern, run with `npm run check` against a local SQLite log.

## Underlying SunSynk endpoints used (per inverter, refresh ~1×/min)

| Purpose | Endpoint |
|---------|----------|
| Inverter list | `GET /api/v1/inverters?page=1&limit=20&...` |
| PV / input | `GET /api/v1/inverter/{sn}/realtime/input` |
| AC output | `GET /api/v1/inverter/{sn}/realtime/output` |
| Grid | `GET /api/v1/inverter/grid/{sn}/realtime?sn={sn}` |
| Battery | `GET /api/v1/inverter/battery/{sn}/realtime?sn={sn}&lan=en` |
| Load | `GET /api/v1/inverter/load/{sn}/realtime?sn={sn}` |
| Day history | `GET /api/v1/plant/energy/{plantId}/day?date={YYYY-MM-DD}&id={plantId}&lan=en` |

---

## Field catalog

Legend for **Used**: ✅ shown on dashboard · ⬜ fetched/available but not displayed.

### ☀️ PV / Solar — `/realtime/input`

| Field | Unit | Meaning | Used |
|-------|------|---------|:----:|
| `pac` | W | Total PV power now | ✅ |
| `etoday` | kWh | PV generated today | ✅ |
| `etotal` | kWh | PV generated lifetime | ⬜ |
| `pvIV[]` | — | Per-string array (below) | ✅ |
| `mpptIV[]` | — | Per-MPPT array (empty on this hw) | ⬜ |
| `grid_tip_power` | W | — | ⬜ |

**`pvIV[]` per string:** `pvNo`, `vpv` (V), `ipv` (A), `ppv` (W), `todayPv` (kWh), `sn`, `time`.
→ String-level diagnostics: spot a dead/shaded string (e.g. string 1 idle at ~1 V, string 2 producing).

### 🔋 Battery — `/battery/.../realtime` (richest endpoint)

| Field | Unit | Meaning | Used |
|-------|------|---------|:----:|
| `power` | W | Battery power (magnitude) | ✅ |
| `soc` / `bmsSoc` | % | State of charge | ✅ |
| `voltage` / `bmsVolt` | V | Pack voltage | ✅ |
| `current` / `bmsCurrent` | A | Current; **sign = charge/discharge** | ✅ |
| `temp` / `bmsTemp` | °C | Pack temperature | ✅ |
| `capacity` / `correctCap` | Ah | Rated capacity (200 Ah here) | ⬜ |
| `etodayChg` / `etodayDischg` | kWh | Charged / discharged today | ⬜ |
| `emonthChg` / `emonthDischg` | kWh | This month | ⬜ |
| `eyearChg` / `eyearDischg` | kWh | This year | ⬜ |
| `etotalChg` / `etotalDischg` | kWh | Lifetime | ⬜ |
| `chargeVolt` / `dischargeVolt` | V | Target voltages | ⬜ |
| `chargeCurrentLimit` / `dischargeCurrentLimit` | A | BMS limits | ⬜ |
| `maxChargeCurrentLimit` / `maxDischargeCurrentLimit` | A | Max limits | ⬜ |
| `type`, `status`, `numberOfBatteries` | — | Battery type / state / count | ⬜ |
| `bms1Version1/2` | — | BMS firmware | ⬜ |
| `*2` fields (`current2`, `voltage2`, `soc2`, …) | — | **Second bank** — `null` = single bank | ⬜ |
| `batterySoc1`/`Current1`/`Volt1`/`Power1`/`Temp1` | — | Per-pack breakdown | ⬜ |
| `batt1Factory` / `batt2Factory` | — | Battery vendor | ⬜ |

### 🔌 Grid — `/grid/.../realtime`

| Field | Unit | Meaning | Used |
|-------|------|---------|:----:|
| `pac` | W | Grid power, **+ import / − export** | ✅ |
| `fac` | Hz | Grid frequency | ⬜ |
| `pf` | — | Power factor | ⬜ |
| `qac` | VAR | Reactive power | ⬜ |
| `etodayFrom` / `etodayTo` | kWh | Imported / exported **today** | ⬜ |
| `etotalFrom` / `etotalTo` | kWh | Imported / exported **lifetime** | ⬜ |
| `vip[]` | — | Per-phase `{volt, current, power}` | ⬜ |
| `status` / `acRealyStatus` | — | Grid / relay status | ⬜ |
| `limiterPowerArr[]` / `limiterTotalPower` | W | Export limiter / CT clamp readings | ⬜ |

### 🏠 Load — `/load/.../realtime`

| Field | Unit | Meaning | Used |
|-------|------|---------|:----:|
| `totalPower` / `upsPowerTotal` | W | Total load now | ✅ |
| `dailyUsed` | kWh | Load energy today | ✅ |
| `totalUsed` | kWh | Load energy lifetime | ⬜ |
| `vip[]` | — | Per-phase `{volt, current, power}` | ⬜ |
| `upsPowerL1` / `L2` / `L3` | W | Per-phase backup/UPS load | ⬜ |
| `loadFac` | Hz | Load frequency | ⬜ |
| `smartLoadStatus` | — | Smart-load relay state | ⬜ |

### ⚡ Inverter output — `/realtime/output`

| Field | Unit | Meaning | Used |
|-------|------|---------|:----:|
| `pac` | W | AC output power | ✅ |
| `pInv` | W | Inverter power | ⬜ |
| `fac` | Hz | Output frequency | ⬜ |
| `vip[]` | — | Per-phase `{volt, current, power}` | ⬜ |

### 🏷️ Inverter metadata — `/inverters`

`sn`, `alias`, `model` (`equipModel`), `status` (online/offline), `plant.id` + `plant.name`,
`softVer` / `hmiVer` (firmware), `gsn` (datalogger serial).

### 📈 History — `/plant/energy/{plantId}/day` (upstream)

Per-plant, per-day, **5-minute resolution (~288 points/day)**. Series:
**PV** (W), **Battery** (W), **SOC** (%), **Load** (W), **Grid** (W). This is the
upstream feed `recover` reads to backfill logger-offline minutes — the dashboard's
own day chart comes from `api_day`, built on our minute log.

**How far back:** any date is accepted, but the cloud only has data from when the
plant first reported — i.e. commissioning, **not** a fixed retention window. Dates
before that return `HTTP 200` with an **empty** `infos` array (no error), so the
caller treats "empty" as "no data for this day". On this account data begins
**2026-05-26**. The history window therefore grows by one day per day; it isn't
trimmed from the back. `api_history_earliest` reports the floor.

Note the *5-minute detail* above is not retained indefinitely — roughly 1–2 weeks —
which is why `recover` sweeps a rolling 14-day window and why keeping our own
minute log matters at all. The daily/monthly **kWh totals** do go back to
commissioning, and those are what `sync-plant-energy` caches.

### 🔎 Endpoint survey — 5 Sep 2026 (api.sunsynk.net, web login)

Probed every path we could name against the master inverter. Anything not listed
here answered `No Permissions` (per-inverter `settings`, `alarm`, `event*`, `summary`,
`version`, `ct`, `dc`, `bms`, `ups`, `gen`, `meter`, `energy`, `statistics`, `pv`,
`realtime`, `realtime/temperature`, `realtime/dc|ac|bms|gen`) or `404`
(`plant/{id}/flow`, `eventList`, `alarm`, `generation`, `weather`).

**Usable and not yet used**

| Endpoint | What it gives | Verdict |
|---|---|---|
| `GET /inverter/{sn}/flow` | `pvPower`, `battPower`, `gridOrMeterPower`, `loadOrEpsPower`, `upsLoadPower`, `soc`, `genPower`, `pv[]{power}` per string, direction booleans (`toBat`, `gridTo`, …) | All five spine values in **one call**, matched the five realtime endpoints exactly on both inverters. Quirk: top-level `pvPower` reads `0` while `pv[].power` carries the strings — sum the array. No voltages, frequencies, relay status, temperatures or kWh counters, so it cannot replace grid/battery for alerts. |
| `GET /inverter/{sn}` | firmware (`masterVer`, `softVer`, `hmiVer`, `bmsVer`), `ratePower`, `brand`, `pvNum`, plant + installer details, `etoday/emonth/eyear/etotal` | Richer metadata than `/inverters`; once a day is plenty. |
| `GET /plant/{id}/realtime?sn=` | plant `pac`, `etoday/emonth/eyear/etotal`, currency, `income`, `updateAt` | Plant-level only. `updateAt` is the cloud's own freshness stamp. |
| `GET /plant/{id}/inverters?…` | same rows as `/inverters` scoped to a plant | Interchangeable. |
| `GET /plant/energy/{id}/total?lan=en` | lifetime kWh: PV, load, sold, purchased, charge, discharge | Six counters in one call. |
| `GET /inverter/{sn}/month\|year\|total?…&column=pv` | daily/monthly kWh per inverter | Per-inverter version of the plant energy feed. |
| `GET /inverter/gen/{sn}/realtime`, `GET /inverter/meter/{sn}/realtime` | generator and CT-meter readings | Zero / `Unconnected` on this hardware; relevant for customers with a genset or external meter. |
| `GET /weather?lan=en&date=&lonLat=lon,lat` | current conditions, sunrise/sunset | We use our own source. |
| `GET /plant/{id}/events?lan=en&sdate=&edate=&page=&limit=` | alarm/event list | Works (empty here). Needs `sdate`/`edate`. |

**Per-inverter minute history — `…/day?lan=en&date=D&edate=D&column=…`**

| Path | Columns that return anything |
|---|---|
| `/inverter/battery/{sn}/day` | `soc` → SOC (%) |
| `/inverter/grid/{sn}/day` | `pac` → P-grid (W), `fac` → F-grid (Hz) |
| `/inverter/load/{sn}/day` | `pac` → P-load (W) |
| `/inverter/{sn}/input/day` | any token → V-pv-1/2 (V); `ipv` → I-pv-1/2 (A) |
| `/inverter/{sn}/output/day` | `pac` → P-inv, `fac`, `vac1`, `iac1`, `vac2` |

Facts that matter:

- **Resolution is the device's upload cadence, not 5 min.** Master: 1,278 samples/day
  (~67 s). Slave: **288/day — it uploads every 5 minutes**, which is why its realtime
  feed repeats the previous minute ~80% of the time. Polling the slave every minute
  buys nothing four times out of five.
- **Retention is at least two months** (2026-07-01 returned a full day on 5 Sep;
  2026-06-01 was empty). The "1–2 weeks" above applies to the *plant* feed's 5-min
  detail, not to this.
- **Missing:** battery power/voltage/current/temperature, grid voltage, relay status,
  PV power (only string V and I; multiply), kWh counters. So history can backfill the
  spine (grid, load, SOC direct; PV from V×I; battery by balance) but not the alert
  inputs.
- `date`/`edate` do not span days: a 3-day range returned only the first day. One
  call per day per column set.
- Timestamps are the device's own. Around the 4 Sep 11:15 outage the grid series
  reads `0 W / 0 Hz` at 11:13:59 and then nothing until 11:15:44 — the inverter
  did not upload during the dead minute, so the cloud has no dead-grid sample either.
- `/inverter/{sn}/day` (no sub-resource) exists but needs an undocumented `params`
  and returned 500 on every guess.
- `pvIV[].time` on `/realtime/input` is the device data timestamp — the one field
  that says whether a realtime payload is new or a repeat.

**Official host (`openapi.sunsynk.net`, app-key signed — what production uses).**
Re-run through the shared client the same day. The official host is a strict subset:

| Available on the official host | Not available (404 / 403) |
|---|---|
| the five per-inverter realtime endpoints | `/inverter/{sn}/flow` |
| `/inverters`, `/plant/{id}/inverters` | `/inverter/{sn}` detail |
| all five `…/day` per-inverter history endpoints, same columns, 2+ month retention | `/plant/{id}/realtime` (plain 403 for this key) |
| `/plant/energy/{id}/day\|month\|year\|total` | `/plant/{id}/events` |
| `/inverter/{sn}/month\|year\|total` | `gen`, `meter`, `weather`, `settings`, `alarm` |

So the flow shortcut is web-host only and off the table. Everything the product
stores comes from the five realtime endpoints, and the per-inverter history is the
one unused capability worth building on (backfill + a real freshness signal).

### 🔎 Inverter settings probe — 7 Nov 2026 (openapi.sunsynk.net, the production key)

Asked for the battery reserve (Low SOC / Shutdown SOC), which pvbiz shows on its read-only
Inverter settings page. Master 2508290475, via the temporary `recover ?dry=1&probe=` path (removed since; SOLAR-790 plan 3b).
Every path answered `HTTP 404 API not found` from the gateway: `/common/setting/{sn}/read`
(with and without `?lan=en`), `/inverter/{sn}/setting`, `/inverter/{sn}/settings`,
`/inverter/setting/{sn}`, `/inverter/{sn}/read`, `/setting/{sn}/read`,
`/inverter/{sn}/setting/read`, `/inverter/battery/{sn}/setting`. The official host has no
settings read; pvbiz most likely uses the web host with a stored login, which we don't keep.
So the reserve stays the owner's to set (SOLAR-382).

### 🔎 Endpoint survey — 13 Sep 2026 (openapi.sunsynk.net, the production key)

A systematic `column=` sweep of the five per-inverter `…/day` endpoints, run
through the deployed `recover` function against 2026-09-12 (a full day), master
inverter 2508290475 first, then confirmed on the home slave and all three of the
parents' inverters (plant 495944). ~60 tokens per endpoint; only hits are listed.
Anything not in the table returned `200` with an empty `infos` array.

| Endpoint | Token → label (unit) | Notes |
|---|---|---|
| `/inverter/battery/{sn}/day` | `soc` → **SOC** (%) | The only column. `power`, `pbat`, `vbat`, `ibat`, `voltage`, `current`, `temp`, `bms*`, `chg`/`dischg`, `etodayChg`… all empty, on every firmware tried (2023, 2025). **Battery power is not in per-inverter history.** |
| `/inverter/grid/{sn}/day` | `pac` → **P-grid** (W), `fac` → **F-grid** (Hz) | No voltage, current, pf, kWh or relay columns. Off-grid plant reads `0 W / 0 Hz` all day. |
| `/inverter/load/{sn}/day` | `pac` → **P-load** (W) *or* **Total Load Power** (W); `etoday` → **Daily Consumption** (kWh); `etotal` → **Cumulative Consumption** (kWh) | The `pac` label differs by firmware: `P-load` at home, `Total Load Power` on all three parents' inverters. `invhistory.ts` matches on `p-load` / `pac` / `load`, so both parse. Daily/cumulative kWh at sample resolution is new. |
| `/inverter/{sn}/output/day` | `ppv` → **P-pv** (W); `pac` → **P-inv** (W); `fac` → **F-ac** (Hz); `vac1`/`vac2` → **V-ac-1/2** (V); `iac1`/`iac2` → **I-ac-1/2** (A); `dc_temp` → **DC TEMP** (℃); `igbt_temp` → **AC TEMP** (℃); `temp1` → both temps | Inverter temperatures are new. `vac3`/`iac3`, `temp`, `ac_temp`, `pinv`, `pf`, `qac`, `etoday` empty. Parents' inverters report DC TEMP as a flat 25 ℃ (sensor absent); AC TEMP is real on all five. |
| `/inverter/{sn}/input/day` | every token → **V-pv-n** (V); `ipv` → **I-pv-n** (A) | Unchanged from 5 Sep. |
| `/inverter/{sn}/day` (bare) | — | Now a plain `404 API not found` (was 500 on 5 Sep). No `column` on a sub-resource endpoint → `400 Parameter column is required`. |

**`column` takes a comma-separated list.** `output/day?column=ppv,pac,fac,vac1,iac1,dc_temp,igbt_temp`
returned all seven series in one ~1 s call; `grid?column=pac,fac` and
`load?column=pac,etoday,etotal` likewise. Unknown tokens in the list are ignored,
not rejected. The 5 Sep note that `column` takes one token was wrong. So a whole
inverter-day is **four calls** (one per endpoint) even with the extras, and the
per-string V/I fallback needs one call, not two. Not changed in `invhistory.ts` yet.

**Sample counts, 2026-09-12** (= the datalogger's upload cadence, same on every column):

| Inverter | Plant | Samples | Cadence |
|---|---|---|---|
| 2508290475 (master) | 538820 | 1,276 | ~68 s |
| 2512082438 (slave) | 538820 | 288 | 5 min |
| 2303222237 | 495944 | 1,431 | ~60 s |
| 2303251204 | 495944 | 284 | 5 min |
| 2504193036 | 495944 | 1,257 | ~69 s |

**Events list, 26 Oct 2026 (official host, SOLAR-192).** `GET /events?lan=en&type=N&page=1&limit=20&sdate=YYYY-MM-DD&edate=YYYY-MM-DD`
answers on the production key. `type` and `sdate` are required (`400 Parameter … is required`
without them). With a range of up to 26 days it returns `{ nextToken: null, record: [] }`;
a 4-month range (Jul–Oct) and `sdate` with a time both return `data: null`. Types 0, 1, 2, 3
and -1, with or without `plantId`/`sn`, all came back empty for 495944 and 538820, 1–26 Oct.
A second sweep the same day, types 1–3 in five chunks of up to 26 days from 1 Jul to 26 Oct,
was empty on both plants too (30 calls).
Not known yet: what each `type` means, what a record looks like, whether the list is
per-user or per-plant. `nextToken` suggests token paging, not `page`. Still `404` on this
host: `/plant/{id}/events`, `/plant/{id}/alarms`, `/inverter/{sn}/events|alarm|alarms|fault|faults`, `/alarms`.

**Web app path list, 20 Nov 2026.** The SunSynk Connect web app bundle (`sunsynk.net/static/js/app.9be295b1.js`)
names 594 paths; full list in `research_notes/sunsynk-web-paths.txt`. Not yet in this file and worth a probe:
`/inverter/{sn}/pvIVRealtime`, `/inverter/eps/{sn}/realtime|day`, `/plant/{id}/power/day|month|year|total`,
`/plant/energy/{id}/flow`, `/plant/energy/{id}/generation/use`, `/plant/{id}/info`, `/chart/param/{sn}/day`,
`/chart/param/multiple/day`, `/inverter/params`, `/equip/{sn}/realtime`, `/battery/{sn}/realtime|day|info`,
`/battery/{sn}/batteryWorkData`, `/event/{sn}/realtime`, `/event/oneHour`, `/workdata/event`, `/gateway/{sn}/uploadCycle`,
`/logger/getInverterLogger/`, `/plants/queryStationState`, `/plant/{plantId}/getShareUsers`, settings read
`/common/setting/{sn}/read` (and `/sunsynk/store/singlePhase|threePhase/{sn}/read`).
Public clients (vincebaden-svg/Sunsynk-HomeAssistant, c-scoot/ha_sunsynk, hermitdave/IntelligentSunsynk) log in on
`openapi.sunsynk.net` and send that token as a Bearer to `api.sunsynk.net`, including `common/setting/{sn}/read`
and `/set`.

**Tested 20 Nov 2026: our openapi token works on `api.sunsynk.net`.** Bearer only, no app-key signature. Run from
the database with `net.http_get` (token never leaves Postgres), plant 538820, master 2508290475, ~85 GET calls, no
rate-limit errors. Read only; nothing was written. Results:

| Call | Result |
|---|---|
| `/inverter/{sn}/day?lan=en&date=D&edate=D&params=<ids>` | **Any value in the catalogue, full day, one call.** 32 ids → 32 series × 1,253 samples (2.5 MB). Includes P-bat, V/I/T-bat, BMS temp/voltage/current, Relay Status, V-grid-L1, Import/Export kWh. `date`≠`edate` → `max days 1`. Back to ~late Sep (21 Sep had data; 20 Aug empty). Slave: 288 samples. This is the `params` the 5 Sep note could not guess. |
| `/inverter/params?lan=en&devType=2&sn=` | The catalogue: groups Grid, Inv, String, Battery, Load, Eps, Meter, Generator, MI with ids, labels, units. E.g. 16 SOC, 17 T-bat, 18 V-bat, 19 I-bat, 20 P-bat, 21 P-load, 23 P-grid, 44 V-grid-L1, 84 Import, 85 Export, 105 BMS Temperature, 751 Relay Status. Same as `/chart/param/equip?equipType=2`. |
| `/workdata/dynamic?sn=&dateRange=D,D&type=1&lan=en&page=1&limit=10` | Raw register dump per upload, ~120 columns: fault codes 1–4, warning words, relay status, battery temp/volt/current/power, grid/inverter/load V and I per leg, all kWh counters, firmware. 11 rows per page, next page via `nextStartPrimaryKey`. Back to at least 21 Sep. |
| `/common/setting/{sn}/read` | All inverter settings (~370 keys: work mode, time-of-use slots, battery caps, export limit). Master and slave. |
| `/plant/energy/{id}/flow`, `/inverter/{sn}/flow` | Whole-plant and per-inverter flow, one call each. |
| `/plant/{id}?lan=en`, `/plants/queryStationState?plantId=&lan=en` | Plant detail: lat/lon, timezone, kWp, installer, products. |
| `/inverter/{sn}?lan=en` | Inverter detail: logger `gsn`, firmware, `ratePower`, `custCode` 29, `protocolIdentifier` 2, `equipType` 2. |
| `/gateways?lan=en&status=-1&page=1&limit=10` | Loggers with `uploadCycle`, signal, firmware. `/gateway/{gsn}/uploadCycle` → 60 (master logger). A POST version sets it; not tried. |
| `/plant/{id}/power/day|month|year|total` | 5-min PV for a day; daily/monthly kWh. |
| `/inverter/eps/{sn}/realtime`, `/inverter/meter/{sn}/realtime`, `/inverter/meter/{sn}/day` | Backup output per phase; load + CT meter. |
| `/plant/{id}/eventCount`, `/plant/{id}/emsDeviceCount`, `/plant/{id}/inverterCount?invType=-1` | Fault/warning/offline counts. |
| `/plant/{id}/getShareUsers?page=1&limit=10` | Who the plant is shared with. |
| `/events`, `/device/events`, `/plant/{id}/events` | Answer, empty here. |
| No Permissions | `/inverter/{sn}/pvIVRealtime`, `/battery/{sn}/*`, `/sunsynk/store/*/read`, `workdata/dynamic` type 2 |
| 500 / unsolved | `/chart/param/{sn}/day`, `/workdata/event`, `/workdata/battery/event`, `/batteries`, `/messageTd/messages`, `/equip/chart/day` (empty) |

**Official host, same calls, 20 Nov 2026** (signed, production key, temporary function). Answer:
`/plant/energy/{id}/flow` (41 keys, whole-plant flow in one call) and `/plant/{id}?lan=en` (27 keys, plant detail).
`404 API not found` on `/inverter/{sn}/day` (with `params=`), `/inverter/params`, `/workdata/dynamic`,
`/common/setting/{sn}/read`, `/gateways`, `/gateway/{gsn}/uploadCycle`, `/plant/{id}/power/day`,
`/inverter/eps/{sn}/realtime`, `/plant/{id}/eventCount`, `/plants/queryStationState`. So the rich history, settings
and raw readings are web host only. Using the web host is outside the official API SunSynk gave us.
Path parameters for the rest are in the page chunks (`sunsynk.net/static/js/chunk-*.js`).

**`/inverter/{sn}/flow`** on the official host: `404 API not found` (confirmed
again; the 5 Sep table stands). The five realtime endpoints answered normally in
the same second, so there is no single-call shortcut on this key.

**What this means**

- Battery power history: the web host's P-bat (id 20, in the same one call) since SOLAR-787,
  turned to + charging by the plant's stored sign (plant_config.batt_positive_means). Without it (official host, days the web host no longer
  keeps) it stays `batt = pv + grid − load`, which counts inverter losses as charging; those
  minutes carry `agg_minute.batt_calc = true`.
- New and free with the four calls we already make: inverter **AC/DC temperature**,
  **AC voltage/current/frequency** (per inverter, minute-ish), and **load kWh
  today/cumulative** at sample resolution. Alert-grade voltage/frequency history
  is therefore recoverable for outage forensics; battery voltage/current/temperature
  and grid relay state still are not.

---

## High-value additions not yet on the dashboard

Both are *already fetched* — only display work remains:

1. **Grid import/export kWh** (`etodayFrom`/`etodayTo`, `etotalFrom`/`etotalTo`) — billing / self-consumption.
2. **Per-string PV** (`pvIV[].vpv/ipv/ppv`) — panel-string diagnostics.

Also cheap to add: battery throughput (`etodayChg`/`etodayDischg`), lifetime PV (`etotal`),
per-phase + UPS/backup load, power factor & frequencies.

## Data caveats

- SunSynk's cloud updates ~once/minute — that's the real "live" ceiling.
- Junk sensor values appear: one inverter reports battery `temp: -100 °C`. Filter
  obviously-bad readings before displaying.
- Lifetime totals can look low (`etotalChg ≈ 37 kWh`) — the plant only started
  reporting to SunSynk Connect on **2026-05-26**, so there are only a few days of
  history regardless of what the inverter serials (2508…, 2512…) suggest.
- Battery power sign convention varies by firmware — see `BATTERY_POSITIVE_MEANS` in `.env`.
</content>
</invoke>
