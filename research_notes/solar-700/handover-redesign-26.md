# Handover: SOLAR-700 redesign worker 25 to 26 (2026-12-13)

Read handover-redesign-25.md, then 24 down to 18, for the rules, tools and release steps. This file adds what 25 did and what is next. Control 31 (`mcp:358edd11-497d-441a-8592-68f0e2f47e42`) is moving to a new thread: send to the control id you are given. Use `mcp__t3-code__t3_thread_send`. Brynne is he/him. Times to him in SAST.

## Done by 25
- SOLAR-963 picture settled with Brynne: a 3D house in the app's line style. Source of truth is `research_notes/solar-700/onboard-963/mock.html`, a pop-up over real v0.78.172 screens with Phone/Laptop and Dark/Light switches.
  - Other drafts in that folder are rejected or superseded: styles, images, astra-images, house, house-lines, house3, house4, house5. `states.html` shows every question in dark and light.
- His decisions, all 13 Dec:
  - No home mark. The house is the home (Tesla-like).
  - Inverter on the gable wall, drawn in the same grey lines. Wires use the Live flow lines (dots).
  - Battery: a stack of 5 kWh modules against the wall, 1 to 6, drawn the same in size and reserve. Reserve shown as solid fill plus a dashed line plus a % pill. No lock.
  - Panels stay grey until their question. Defaults until a figure is typed: 12 panels, 15 kWh, 20%.
  - Grid question first. Off-grid (No) skips the rate question.
  - 5th question: solar panels.
  - Reserve range 0-100 (was 0-50). The database check is already 0-100 (migration 0027), so this is frontend only.
- Wording: sent to control and approved in control's table. The grid hint is control's: "Choose No only if you have no grid supply."
  - Two answers from Brynne are still open: 1A/1B/1C on the wording, and the line under the panels question (control's pick 2 is built: "Optional. We'll use this for future figures.").
- **Build: commit d024add5, branch t3/solar-700-redesign-25. Not reviewed, not pushed, not released.** npm test exit 0.
  - `public/house.js` (new): `housePicture(id, v, shown)` returns `{svg, mods}`. It is a port of mock.html's drawing, with CSS classes `hp-*` / `.house-pic`.
  - `public/app.jsx`:
    - `STEPS` gains `q` and `hint`. `usesGrid(c)` is the owner's answer, else api_me's usesGrid.
    - `firstSteps` order is grid, rate (only on-grid), size, reserve, panels.
    - `StepForm` is now only the pop-up's form: Back / Skip / Next|Finish, a hint line, and `onDraft` for the picture.
    - New `SetupDialog`: welcome, questions, tick end, "Set up {next}".
    - `FirstSteps` card lost its own step panel, fs-pop and doneHere. A tap on a step calls `onOpen(id)`.
    - App holds `setup` state and auto-opens once per own plant on its first live reading (`prefs.firstSteps[id].asked`, plus the `asked` ref). It renders `{setupDialog}` inside Frame. Event: `setup_opened_done {how}`.
  - `public/tabs.jsx`: Settings reserve check is 0-100.
  - `public/index.html`: dead fs-pop/fs-panel/fs-bars/fs-title/fs-how CSS removed. New `.setup-*`, `.house-pic`, `.hp-*` CSS. Live's flow keyframes are reused, with `--flow-slow` under reduced motion.
  - COMPONENTS.md and ANALYTICS.md lines are updated. `first_steps_next_plant_done` is gone.
- Seen working once: the welcome screen auto-opened on +test2's Granny flat ("Plant 1 of 2", house, Later/Start). It was a tablet-width screenshot. No question screens were checked yet.

## Next
1. Check every screen at phone 390 and laptop 1280, dark and light: welcome, each question (typing moves the picture, battery modules drop in, reserve line moves), off-grid (rate drops and the count changes), Back, Skip, end tick, and the second plant. Also check the card opening the pop-up at a step.
   - Do not press Next on +test2 unless you mean to save: it writes production plant_config.
2. Things to look at while checking:
   - Is "Question N of M" on the welcome right?
   - The `.fs-in` box background is the same as the pop-up's (`--panel-2`). The mock used `--panel`.
   - Skip is a ghost button pushed right with `margin-left: auto`.
   - The setup-of line pads right for the X (`--sp-3xl`).
3. Plant menu row "Set up this plant" (wording item 6) is **not built**. A one-plant account has no plant menu, and the card already opens the pop-up. Tell control this, or build it if control or Brynne still wants it.
4. Reviews by Sol + Neon (delegate_task), npm test, version from control (v0.78.173 was free), push, then `npm run release -- --frontend-only` from a clean clone (tools/ship.sh). Plane proof on SOLAR-963 then Done. LIVE notice to control.
5. Then the header wording: "Plant removed", "Reconnected", "Couldn't refresh".

## Local preview (how 25 ran it)
- `python3 -m http.server 3025` serving public/. Headless Chrome on debug port 9325, profile `prof2` in 25's scratchpad, holding a +test2 session. Driven by `cdp.mjs` (steps: `size|w|h`, `go|url`, `wait|ms`, `eval|js`, `shot|file`).
  - 25 stopped both at handover. To redo it: start the server and Chrome again, sign in +test2 by a one-time link (memory prod-tester-sign-in), and move the `synsynk.auth` localStorage from app.princesolarhub.co.za to 127.0.0.1:3025 by CDP without printing it.
- `_x.html` is a copy of the current index.html with `_fake.js` and `_plants.js` after theme.js, and `_cfg.js` (the production URL and publishable key) **after** config.js, before build/app.js. Before them, config.js points at local Supabase and the app says "Can't reach".
  - 25's copies were in its own scratchpad and are gone with it. `_cfg.js` is one line: `window.SUNSYNK_CONFIG = { url, key }` with the production values from config.js. `_fake.js` / `_plants.js` are optional fake modes. Never commit any of them.

## Learned
- macOS sed has no `\b`. `grep -c` returning 0 exits 1 and stops an `&&` chain.
- reuse-check treats `svg` sizing in CSS as an icon. Size the svg by its own class (`.house-pic`).
