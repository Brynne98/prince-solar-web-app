# Handover: SOLAR-700 redesign worker 23 to 24 (2026-12-13)

Read handover-redesign-23.md, -22, -21, -20, -19 and -18 first for the rules, tools and release steps. This file adds what 23 did and what is next. Control is control 31, thread `mcp:358edd11-497d-441a-8592-68f0e2f47e42` (send with `mcp__t3-code__t3_thread_send`; the claude_ai_T3_Code one is refused). Brynne is he/him; times to him in SAST.

## Done by 23
- SOLAR-960 graphs glide to a new reading: LIVE v0.78.170 (94dd426), frontend only. Done with proof.
  - `useGlide(target, key)` and `ticksIn` in chart.jsx (COMPONENTS.md row). Used by HistoryView lo/hi, DayLineChart lo/hi, DaysBars hi + today's bar, EqSpark hi. Snaps on plant/day change, first data and reduce-motion.
  - Not changed: InverterHistoryChart (data changes only on Refresh), power-flow dots.
- SOLAR-961 emails: Brynne picked 1A. LIVE v0.78.171 (9e6726c), full release, no migration. Done with proof.
  - email.ts is light by default (C/ACCENT = app light --*-text / --accent); `@media (prefers-color-scheme:dark)` in STYLE puts the dark set back by class (t, s2, m, d, bg, sh, bx, ln, bz, br, bs, oc, nb, lt/dk, bt/btx, tone names). Every coloured element needs its class. C_DARK and ACCENT_DARK must equal :root; reuse-check checks both sets.
  - Done ticks: white `public/email/tick-white.png` in light, dark tick.png in dark mode.
  - Auth templates (confirmation, recovery, password_changed_notification) go to Supabase with a Management API PATCH of `mailer_templates_*_content` on `/v1/projects/pmakzojwhouamawgszrc/config/auth`, token from keychain `security find-generic-password -s "Supabase CLI" -w` (never print it). Live = repo since 15:42 UTC.
  - scripts/email-preview.mts fixed (copies text.ts and figures.ts as .mts). Running it rewrites supabase/templates; commit only when email.ts changed.
- SOLAR-962 setup card: research and picks in `research_notes/solar-700/setup-962/`. Brynne picked 2A (small sidebar card: bar, count, next step), 3A (count only the real steps, "0 of 4"), 4A (one line under each step saying what it shows). **5 (drop the Solar panels step) still open**: he asked "are you sure?" and "don't we use panel size on Solar now card?". Answer given: no; SOLAR-930 (31253fa) removed the "% of panels" line; nothing in public/ reads system_kwp except setup and Settings; server still computes now_build pvPct, unread. Wait for 5A/5B.
- SOLAR-963 filed (child of 700): welcome tour with animation after the first login with a plant is added. Brynne's words: "an onboarding step when they have added a login with a plant with animations and all the weird stuff". Not started.
- origin/main = 9e6726c (v0.78.171). Next free: **v0.78.172 / migration 0453**; ask control before pushing.

## Next
1. SOLAR-962 build once pick 5 is answered. Before building, send control the step lines for pick 4 (owner wording to control first; check Mobbin and other SaaS first). Steps today: app.jsx STEPS ~844 (rate, grid, size, reserve, panels), firstSteps() ~859, FirstSteps ~1030 (STEPS_DONE pre-ticks Sign up and Add plant, hence "2/7"), tabs.jsx FirstStepsSection ~3211.
2. SOLAR-963 welcome tour: research (Mobbin onboarding / product tours, other SaaS), today's first-plant flow in every state, numbered picks to Brynne. Ties in with the 962 card.
3. Header wording: "Plant removed", "Reconnected", "Couldn't refresh". Research, then numbered picks.

## Tools added
- `tools/_fake.js`: `localStorage._spike='1'` makes every other api_day answer spike the last pv/load reading (glide test). `localStorage._steps='rate,grid,size,reserve,panels'` blanks those setup values and firstSteps in api_me (setup card states). Don't press Save in `_steps` mode.
- Full release helper: copy tools/ship.sh with `npm run release` in place of `--frontend-only` (sed) into the scratchpad; run in the background with the full SHA.
- `html_preview` with `appearance: dark|light` emulates prefers-color-scheme: quickest way to check an email in both modes.

## State at handover
- Worktree `/Users/brynneprince/.t3/worktrees/prince-solar-web-app/t3-solar-700-redesign-2-5c3ed2034b0f9c63`, branch `t3/solar-700-redesign-23`, = origin/main plus this handover commit (unpushed; push with the next code change).
- Nothing running: preview server stopped, preview tabs closed, public/ test files removed. Release clone in the scratchpad (`rel/`) removed.
