# Prince Solar Web App

A dashboard for a **SunSynk Connect** solar install: live solar generation, battery
state of charge, grid import/export, home load, an energy-flow diagram, day charts,
and longer-run trends across **every inverter on the account**.

It also keeps its own minute-by-minute history, which is the point of it. SunSynk's
cloud drops detail after a week or two; this logs every minute (the plant total for
good, per-inverter detail for 90 days), so the
trends, integrity checks and battery-health views have something real to work from.

> Two inverters? No setup needed — every inverter on the account is discovered
> automatically and shown as a combined summary plus a card each.

---

## How it works

The backend runs on Supabase. Nothing needs to stay switched on at home.

```
                    ┌──────────────── Supabase ────────────────┐
                    │                                          │
   pg_cron ─ 1/min ─┼─> poll ──────────────> openapi.sunsynk.net│
   pg_cron ─ 1/min ─┼─> history ───────────> openapi.sunsynk.net│
   browser ─ once ──┼─> link ──────────────> openapi.sunsynk.net│
                    │        │                                 │
                    │        v                                 │
                    │    Postgres  <── api_* functions ────────┼──> browser
                    │    (RLS, authenticated-only)             │    (Cloudflare Pages)
                    └──────────────────────────────────────────┘
```

- **poll** — every minute, reads all five realtime endpoints per inverter and stores
  per-inverter readings, per-string PV, and a summed row on the aggregate spine.
- **history** — one queue for every past day (SOLAR-686): a new plant's 60 days, holes the
  reader saw, a 6-hourly check of the last 14 days, temperatures, and the plant-level kWh
  totals that reach back to commissioning (nightly). Inverter history first, the plant feed
  for what is left (`source='invhistory'` / `'plantfeed'`).

**The browser never talks to SunSynk.** It reads Postgres through `api_*` functions,
nothing else. SunSynk is reached only from Edge Functions, through the **official
API** at `openapi.sunsynk.net` — HMAC-signed with an app key SunSynk issued, then
carrying a per-user bearer token.

**Each user links their own SunSynk login.** Sign in to the dashboard, then enter
your SunSynk Connect username and password once on the Connect screen. The
`link` function exchanges them for a token, keeps the refresh token in
Supabase Vault, and drops the password — it is never stored, logged or echoed.
Your plants then appear under your dashboard user, and only under yours:

- `public.plant_users` maps each plant to the users who may see it. That is the
  tenancy boundary.
- Every data table carries `plant_id`, and RLS lets an authenticated user read
  only plants in their `plant_users` rows.
- Every `api_*` function takes an optional `p_plant`, resolved through
  `my_plant()`: your only plant by default, an error for any plant that isn't yours.

If your SunSynk password later changes, the refresh token dies and the account
flips to `needs_relink`; the dashboard asks you to sign in to SunSynk again, and
your history is untouched.

The publishable key ships in this repo on purpose — it grants nothing by itself.
Every table has RLS and every `api_*` function is granted to `authenticated` alone,
so reading anything requires a signed-in session that has linked a plant.

---

## Local development

Requires [Docker](https://docs.docker.com/get-docker/), the
[Supabase CLI](https://supabase.com/docs/guides/cli), and Node 18+.

```bash
supabase start                 # local Postgres + auth + Edge Functions
supabase db reset              # apply migrations and seed a dev user
npx serve public -l 3003       # serve the frontend
```

Open **http://localhost:3003** and sign in with `dev@local.test` / `devpassword123`
(created by `supabase/seed.sql`; local only).

`public/config.js` switches on hostname, so a page served from localhost talks to the
local stack automatically and production talks to production.

To run an Edge Function locally, put these in `supabase/.env.local` (gitignored):

| var | what |
|---|---|
| `SUNSYNK_APP_KEY` / `SUNSYNK_APP_SECRET` | the app key SunSynk support issues on request |
| `SUNSYNK_USERNAME` / `SUNSYNK_PASSWORD` | your SunSynk Connect login |
| `BOOTSTRAP_USER_EMAIL` | the dashboard user to attach that login to on first poll — `dev@local.test` locally |

The first `poll` links `SUNSYNK_USERNAME` to `BOOTSTRAP_USER_EMAIL` automatically, so
nothing needs to visit the Connect screen for the deployment's own plant. Then:

```bash
supabase functions serve poll --env-file supabase/.env.local --no-verify-jwt
curl -X POST http://127.0.0.1:55321/functions/v1/poll -H "Authorization: Bearer <service key>"
```

`pg_cron` is not enabled locally, so nothing runs on a schedule — invoke functions by
hand. Ports are shifted to the 553xx range so this can run alongside another local
Supabase project.

### Trying other plant shapes without a SunSynk account

`scripts/mock-sunsynk/` stands in for openapi.sunsynk.net with five pretend logins:
a two-inverter home, a shared plant seen by two logins, a three-phase exporter in
London, an off-grid cabin, a grid-tied plant with no battery, and two inverters on
one shared battery.

| SunSynk login | plant | shape |
|---|---|---|
| brynne@mock | 5001 Prince home (JHB, ZAR) | 2 inverters, master 60 s + slave 5 min, battery per inverter, import only |
| family@mock | 5001 (same plant, shared login) | second dashboard user on one plant |
| export@mock | 3001 Old exporter (London, GBP) | 1 inverter, 3-phase, exports, firmware sign = charging positive, lower plant id than 5001 |
| export@mock | 6002 Cabin (Windhoek, NAD) | off-grid, 1 inverter, battery; login paginates at 1 per page |
| nobatt@mock | 6003 Grid-tied (Sydney, AUD) | no battery, exports |
| shared@mock | 6004 Shared bank (Cape Town, ZAR) | 2 inverters, one shared pack, second-bank fields |

Dashboard users: one per customer shape (`export@`, `nobatt@`, `shared@`, `family@local.test`) so tenancy is tested per customer, plus `dev@local.test`, which links every login so the plant selector shows all shapes on one screen. Password for all: `devpassword123`.

Each user pays for Family and chooses every plant its logins bring. Plant ids are given out at
link time, so they are not the mock's own numbers above.

```bash
scripts/staging-local.sh            # the stack, the fake SunSynk, the functions
eval "$(supabase status -o env | grep -E '^(API_URL|SERVICE_ROLE_KEY|ANON_KEY|DB_URL)=')"
export API_URL ANON_KEY SERVICE_ROLE_KEY STATE_DB_URL="$DB_URL"
node scripts/mock-sunsynk/seed-users.mjs
```

Two checks run against it and decide by exit code (CI's staging job runs all three):

```bash
node scripts/mock-sunsynk/tenancy-check.mjs    # every user sees only their plants
node scripts/mock-sunsynk/settings-check.mjs   # settings through api_plant_settings_set, nothing else
```

### Importing existing history

`scripts/etl-sqlite-to-postgres.js` moves a legacy SQLite log into Postgres. It's
re-runnable — every table stages into a temp table and upserts, so running it again
only banks the delta.

```bash
node scripts/etl-sqlite-to-postgres.js --dry-run     # counts only
node scripts/etl-sqlite-to-postgres.js               # -> local stack
node scripts/etl-sqlite-to-postgres.js --url='postgresql://...'   # -> remote
```

---

## Deploying

```bash
supabase link --project-ref <ref>
supabase db push                                   # migrations
supabase secrets set --env-file supabase/.env.local     # incl. SUNSYNK_APP_KEY/SECRET, BOOTSTRAP_USER_EMAIL
supabase functions deploy poll history link
```

Then, once, in the dashboard:

1. **Database → Extensions** — enable `pg_cron` and `pg_net`
2. **SQL editor** — `select vault.create_secret('<secret key>', 'service_role_key');`
3. **Authentication → Users** — add the user you'll sign in as, and set
   `BOOTSTRAP_USER_EMAIL` to that address so the first poll links your plant to it

`supabase/migrations/0009_schedule.sql` registers the cron jobs. It no-ops anywhere
`pg_cron` isn't enabled, which is how it stays harmless on the local stack.

The frontend deploys itself: Cloudflare Pages publishes `public/` from `main`: the app at
app.princesolarhub.com, the showcase at princesolarhub.com. Cloudflare runs `npm ci && npm run build`, which bundles the `.jsx` modules with Vite into
`public/build/` (SOLAR-679 F15). Locally `npm run dev` (the `dashboard` preview) builds,
rebuilds on save and serves `public/`. GitHub Pages is off; the old github.io address no longer works.

---

## Configuration

Solar-model constants live in the `app_config` table, not in code:

| key | meaning |
|---|---|
| `LAT` | latitude for sun geometry |
| `LON` | longitude for sun geometry |
| `PANEL_TILT` | degrees from horizontal |
| `PANEL_AZIMUTH` | compass degrees from north |
| `SOLAR_DNI_BASE` | clear-sky beam attenuation |
| `SYSTEM_KWP` | nameplate kWp, the calibration ceiling |
| `SOLAR_CAL_PERCENTILE` | calibration percentile |
| `SOLAR_CAL_CAP_MULT` | ceiling as a multiple of nameplate |

`PANEL_TILT` / `PANEL_AZIMUTH` fed the solar forecast (removed in 0074, SOLAR-64) and the
clear-sky "potential" curve (retired in 0051).

Battery sign convention is the `BATTERY_POSITIVE_MEANS` Edge Function secret
(`charging` or `discharging`) — flip it if charge/discharge reads backwards versus
the SunSynk app. Storage is normalised to `+ = charging` regardless.

---

## Legacy

`server.js` and `db.js` are the original single-process version: Express serving the
UI and API, polling into a local SQLite file. It's kept because it's the reference
the Supabase port was verified against — every endpoint was diffed against it — and
because it still reads a legacy `data/sunsynk.db`. It is no longer the way this runs.

Two things were deliberately not ported:

- **the `raw` table** — 46 MB of the old 96 MB file, gzipped API payloads with no
  consumer, and a place account identifiers could hide
- **`/api/debug/:sn`** — proxies live to SunSynk, so it must never be publicly callable

---

Unofficial project — not affiliated with or endorsed by SunSynk. The endpoints are
the ones SunSynk Connect's own web app uses and may change without notice.
