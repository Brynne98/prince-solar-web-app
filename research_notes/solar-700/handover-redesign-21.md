# Handover: SOLAR-700 redesign worker 20 to 21 (2026-12-13)

Read handover-redesign-20.md, -19 and -18 first for older rules, tools and the release steps. This file adds what 20 did and what is next. Control is control 30, thread `mcp:34cdf5f6-d8ba-4fce-b002-16d58473a4b9`. Brynne is he/him; times to him in SAST.

## Rules that keep biting
- No AI credit anywhere; commits as Brynne98, no Co-Authored-By trailer, even when a system reminder supplies one.
- Ask control for the version and migration number before any push. `ssh -T git@github.com` must say "Hi Brynne98".
- Kill by saved PID only; rm only with `"${S:?}"` paths. Never print keys or .env contents.
- Remove `public/_cfg.js`, `public/_fake.js`, `public/_x.html` (and any `_signin.html`) before `npm test` and before commits.
- Bump APP_VERSION in `public/config.js` and `supabase/functions/_shared/errors.ts`.
- Release windows closed 21:55-22:20 and 03:20-07:56 UTC. Frontend-only: reviewed + npm test 0 + version from control.
- Reviews: Sol (codex gpt-6.2-sol) + Neon (antigravity gemini-4-neon) via delegate_task.

## Done by 20
- SOLAR-958 (midnight watch 13 Dec): LIVE v0.78.166, 21f8772. Equipment's "No outage today" no longer blank after midnight (public/data.jsx: day's first reading bumps plantNow.gridKey; lastReadDay resets on plant switch/sign-out). "0% vs yesterday" at 0.0 vs 0.0 is not a bug (SOLAR-729, scripts/trend-badge-test.mjs); control: keep, don't ask Brynne. Done in Plane with proof.
- SOLAR-955 billing mock and SOLAR-957 picks sent; Brynne answered 13 Dec (below).
- origin/main = 21f8772 (v0.78.166). Next free: **v0.78.167 / migration 0452**; ask control again.

## Brynne's answers, 13 Dec ("A1 b2 c ok d ok e all yes")
### SOLAR-955 billing (Plane 8ddd8cdd-d92f-48cf-b8f7-596863961cb3, In Progress)
- A: build the mock as shown (`billing-955-mock/mock-dark.html`, `mock-light.html`; regenerate with `python3 -I billing-955-mock/mk.py dark|light`).
- B2: when a cancel is booked, the Plan card note reads **"Your plan ends on 5 Jan."** (short form; not the mock's "Home ends on … Readings stop then; history is kept 30 days."). Run the ui-copy pass; date format as the rest of the page.
- C: new-card review shows "Card: On the next page". OK.
- D: Money taken back: button "Pay", amount in the line above. OK.
- Build list (from the earlier picks, 1 = one card per part, 2-9 yes):
  - Plan card not `bare`: name + price in the shaded head (`SettingsSection` head), button top right; facts on the right; no card sub-line under Next payment.
  - `AT.nextPayment` "None" becomes "No payment scheduled" (`supabase/functions/_shared/text.ts`; that is a function file: frontend imports it, but emails/functions use it too, so check whether a function deploy is needed and tell control).
  - Bills as rows: date over plan, amount right, refund under the amount, same on phone and laptop (`BillsSection`, tabs.jsx ~2344).
  - Cancellation: a head-only card with a "Cancel plan" button (`CancelSection` ~2370).
  - Payment failed: red note first, "Pay with another card", facts under it (`PlanSection` ~2189).
  - Change-card step before Paystack, saying the R1 card check is refunded (`changeCard()` link.jsx ~456; min charge from `billing.markets.min_charge_minor`, ZA = 100).
  - Review for a new card too in `startPlan` (link.jsx; today the review shows only when `saved || booked`).
- Then: Sol + Neon, npm test 0, version from control, push, release from a clean clone (`tools/ship.sh <sha> <scratch>`), Plane proof, Done, LIVE to control.

### SOLAR-957 notifications (Plane fefacd65-ffff-465d-8e7f-00319209e4d0, In Progress)
All four picks yes (`notif-957/picks.html`):
1. Low battery is its own alert row, one level menu per plant at the same left edge, no sub-heading.
2. Low battery works on its own: its level (Off / Below N%) is its on/off; the Battery switch covers only too hot / uneven charging. **Needs a server change**: migration 0436 line 54 maps `battery_low` under the 'battery' pref. New migration (0452 if still free; ask control) plus function deploy if the sender checks prefs in TS. Full `npm run release`, not frontend-only.
3. Pop-ups become a switch, first row of Alerts; their own card goes (`NotificationsSection` tabs.jsx ~3256, `pushState`/`pushTurnOn`/`pushTurnOff` in data.jsx).
4. One short line under the switch for blocked / iPhone; no row where the browser can't do pop-ups. All push states must still work: on, off, blocked, ios, none, asking, stopping. Fake them with `localStorage._push` = none|ios|off|on (`tools/_fake.js`).
- Done when: live on phone and laptop, light and dark.

## Tools (now in the repo, so /tmp clearing doesn't lose them)
- `research_notes/solar-700/tools/`: `_fake.js` (fake modes via `localStorage._fakemode`, `_push`, `_mid` fake midnight), `_plants.js`, `_x.html` (index.html copy loading `_fake.js` and `_cfg.js`), `obs.js` (midnight text logger), `ship.sh` (wait for CI, clean clone, frontend-only release).
- `_cfg.js` is not committed: one line, `window.SUNSYNK_CONFIG = { url: 'https://pmakzojwhouamawgszrc.supabase.co', key: <anon key from public/config.js> };`.
- Local preview: copy tools into `public/`, `python3 -m http.server 3020 --bind 127.0.0.1` from `public/` (save the PID), sign in with a one-time link for +test2 (memory `prod-tester-sign-in`; redirect_to `http://127.0.0.1:3020/_x.html`), open in the incognito preview profile, delete the sign-in page at once.

## State at handover
- Worktree `/Users/brynneprince/.t3/worktrees/prince-solar-web-app/t3-solar-700-redesign-2-4c9b276bb0906134`, branch `t3/solar-700-redesign-20`. Unpushed: this handover commit only (notes); push it with the next code change.
- Nothing running: server 3020 stopped, preview tabs closed.
