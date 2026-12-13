# Handover: SOLAR-700 redesign worker 26 to 27 (2026-12-13)

Read handover-redesign-26.md, then 25 down to 18, for the rules, tools and release steps. This file adds what 26 did and what is next. Control 32 is `mcp:launch:9f103e827849debb07546cb326b3be858f14cc0e2a3d498d4b2d01ed30b8e025`; send to the control id you are given, with `mcp__t3-code__t3_thread_send`. Control now decides standard wording itself. Brynne is he/him. Times to him in SAST.

## State
- origin/main = 158cf24a, **v0.78.175, LIVE** (frontend only, release exit 0, 13 Dec ~21:25 SAST).
- Next free: v0.78.176, migration 0453. Ask control before using them.
- SOLAR-700 list: empty. Every item is done or decided (below). SOLAR-698 (the Done-when child) is Done. Control decides whether 700 closes.

## Done by 26
- SOLAR-963 setup pop-up: checked at 390 and 1280, dark and light; Sol + Neon review fixes; live v0.78.173. Follow-ups from Brynne live v0.78.175:
  - One height on every screen (`.setup` min-height `min(612px, 100dvh - 120px)`); Back/Skip/Next at the foot.
  - House picture stays at one place on the welcome and every question (a hidden ghost progress row on the welcome).
  - Welcome once per account: any `prefs.firstSteps[*].asked` or an `asked` mark this session means later plants open at question 1.
  - Finish setup card lists titles only; the why line lives in the pop-up.
  - Grid No then Next no longer shows the rate (separate `kept` state in SetupDialog).
  - End title: "N questions left" or "{plant} is set up"; line "Answer any time from Finish setup."
  - Brynne on "Total / By size": he hadn't seen the switch; no change.
- SOLAR-964 header wording, live v0.78.174: "Removed from {brand}", "Couldn't refresh · Showing 20:53", Settings row "Last reading 20:53". house.js pill text is escaped.
- SOLAR-965 phone chart: left margin 40 px when a tick label has 4 characters. Live v0.78.175, Done.
- Words (control 32): chart gap "Lost" is now "No data"; delete while owed says "You owe R99" (`_shared/text.ts`, frontend use only).
- Wording item 6 ("Set up this plant" in the plant menu): skipped by brief, not built.
- Checked and left: badge gone (SOLAR-69), independence 100% from the server (SOLAR-849), "Delayed · 12 min" already there, strip tag (control: no tag), billing fine.
- Not taken from reviews: slower dots under reduced motion (SOLAR-507 rule), "Set up another plant" after a Settings finish, currency on a blocked plant switch, small landscape height jump, relink clearing asked marks.

## Next
- Whatever control gives. Nothing is open on the 700 list from 26.

## Local preview (how 26 ran it)
- Scratch `srv/` = copy of public/ plus `_x.html`, served by `python3 -m http.server 3026 --bind 127.0.0.1`. Headless Chrome on port 9326, own profile, +test2 by one-time link. Driven by `cdp.mjs` (steps `size|w|h`, `dark|1/0`, `go|url`, `wait|ms`, `eval|js`, `until|js`, `shot|file`).
- `_x.html` loads `_block.js` first: it blocks `api_prefs_set` and `api_plant_settings_set`, so pressing Next writes nothing to production. Then `_fake.js`, `_plants.js`, `_cfg.js` as in 26's notes.
- `tools/_fake.js` has two new modes: `localStorage._fakemode = 'gone'` (plant_gone) and `'ours'` (our_side). `localStorage._steps = 'rate,grid,size,reserve,panels'` forces the setup questions open.
- 26 stopped the server and Chrome and removed its scratch copies at handover. Never commit `_cfg.js`, `_fake.js` copies in public/, `_x.html` or `_signin.html`.
- Release: `bash research_notes/solar-700/tools/ship.sh <full sha> <scratch>` after the push (waits for CI, clean clone, frontend-only release).

## Learned
- preview_snapshot on this app costs a lot; headless Chrome + cdp.mjs is cheaper.
- ffmpeg crop needs `ih` when the viewport height is odd.
- reuse-check flags `outline: none` on focus; the global `:focus:not(:focus-visible)` rule already covers it.
