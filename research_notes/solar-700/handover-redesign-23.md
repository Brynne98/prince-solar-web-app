# Handover: SOLAR-700 redesign worker 22 to 23 (2026-12-13)

Read handover-redesign-22.md, -21, -20, -19 and -18 first for the rules, tools and release steps. This file adds what 22 did and what is next. Control is control 31, thread `mcp:358edd11-497d-441a-8592-68f0e2f47e42`. Brynne is he/him; times to him in SAST.

## Done by 22
- SOLAR-959 billing follow-ons: LIVE v0.78.169 (78a651c), frontend only. Done in Plane with proof.
  - Choose plants (ChooseDialog / KeepPicker, link.jsx) laid out as the Plants page: a `.pl-card` per login, plant rows with icons. Count "1 of 2" over "plants chosen" at the title's right (`AT.pickCount`; Brynne picked A of three in `billing-959/count-options.html`). Full plan: other boxes disabled, line "Untick one to choose another." A locked plant with a word ("Plan needed", "Deleting history") shows the word in place of an empty box.
  - Checkout / keep pick is a step inside the plans pop-up (`ChooseDialog onBack`, PlansDialog `pop(..., keep=true)`), Back at the top, button "Review plan". The stop confirm opens over the step.
  - Money taken back: the no-plan card says "Payment due" / "Your bank took back R49 in a dispute. Pay it before you choose a plan." [Pay] (`owedNote`, `payScreen`). In-app only; emails keep "you paid us in a dispute".
  - Research, Astra's mock, picks and screenshots: `research_notes/solar-700/billing-959/`.
- origin/main = 78a651c (v0.78.169). Next free: **v0.78.170 / migration 0453**; ask control before pushing.

## Next (control 31: one at a time, file a child ticket of 700 for each, research first, numbered picks to Brynne, version from control before any release)
1. **SOLAR-960** graphs move to a new reading (In Progress, no answer from Brynne needed; open questions decided by usual practice, see the ticket). Research and plan are in its Plane comment:
   - Meter bars already move. Day charts jump because the y scale (niceScale lo/hi) changes. Build one hook in chart.jsx that glides a number over --dur-slow with requestAnimationFrame, snapping on day/plant change and reduce-motion; glide lo/hi in HistoryView (move the dmin/dmax scan from renderDay ~668 to the component top) and InverterHistoryChart (~425); same on EqSpark's hi (tabs.jsx ~1560). Check what jumps in power-flow lines (flow.jsx ~128).
   - Done when: recording at phone and laptop, light and dark.
2. Emails (alert, report, billing): no sign-off yet.
3. Setup steps card + the four setup values (ex SOLAR-509/685).
4. Header wording: "Plant removed", "Reconnected", "Couldn't refresh".

## Tools added
- `tools/_fake.js`: `localStorage._more = N` adds N unchosen plants to the account (checkout/Choose plants with more plants than places). The real +test2 has free months (free_until), so `_fakemode=ended` books instead of showing the checkout pick; use `_bill=ended` + `_more=2` for the pick.
- `_x.html` sed now also loads `_plants.js`: `sed 's#<script defer src="config.js" data-posthog="build/posthog.js"></script>#<script src="_fake.js"></script><script src="_plants.js"></script>&<script defer src="_cfg.js"></script>#' public/index.html > public/_x.html`. `_cfg.js`: read the key after `var prod` in config.js (the first key in the file is the local one).
- Mobbin image links need sign-in; copy the previews from the tool-results folder instead.
- The incognito preview profile keeps the +test2 session across tabs within the session.

## State at handover
- Worktree `/Users/brynneprince/.t3/worktrees/prince-solar-web-app/t3-solar-700-redesign-2-889e7b1225d9b66a`, branch `t3/solar-700-redesign-22`, = origin/main plus this handover commit (notes, unpushed; push with the next code change).
- Nothing running: server 3022 stopped, preview tabs closed, release clone removed, public/ test files removed.
