# Handover: SOLAR-700 redesign worker 24 to 25 (2026-12-13)

Read handover-redesign-24.md, -23, -22, -21, -20, -19 and -18 first for the rules, tools and release steps. This file adds what 24 did and what is next. Control is control 31, thread `mcp:358edd11-497d-441a-8592-68f0e2f47e42` (send with `mcp__t3-code__t3_thread_send`; the claude_ai_T3_Code one is refused). Brynne is he/him; times to him in SAST.

## Done by 24
- SOLAR-962 setup card: LIVE v0.78.172 (705c1b4), frontend only, 18:27 SAST. Done with proof.
  - Small card: label, chevron, x; then a bar row (`.fs-prog`, `Meter`) with "N of M"; starts folded. Each step has a `why` line (control's wording, in `STEPS`). No panels step (STEPS.panels stays for Settings).
  - Per plant: plant menu row shows "Setup X of Y" (`setupLine`). After a plant is done and another waits: "{name} is set up." + "Set up another plant" (`first_steps_next_plant_done`). Rate step offers "Use R2.85 from {other plant}" (`StepForm reuse`). FirstSteps has `key={plantId}`.
  - Reviews: Sol (db84ab6f) and Neon (9887d645) fixed.
- SOLAR-963 welcome tour: built, reviewed, then **removed before release** (71e7c854). Brynne saw it and said he meant a pop-up that asks the setup questions with animations inside it, not a tour. Nothing of the tour shipped.
- SOLAR-963 new direction (Brynne 13 Dec):
  - Centred pop-up (plain `Dialog`), one question per screen: rate, grid, battery size, reserve. A picture on top that reacts to the answer.
  - Skip allowed on every question; skipped ones stay on the Finish setup card.
  - Each own plant in turn; a later plant offers the rate already entered.
  - Account menu gets "Set up this plant" to open it again (he said "sure, let me play with it").
  - Prototype: `research_notes/solar-700/onboard-963/proto.html` (open with html_render). Pictures redrawn by Astra (705c1b4): one scene (sun, panels on the roof, wall battery, pylon, moving dots); each question lights its part; rate tag, kWh label and reserve line follow what is typed; grid No fades the line; theme vars only; reduce motion respected.
  - **Open picks, sent to Brynne, unanswered:** 1 start (A welcome screen first / B straight to question 1), 2 grid question (A Yes/No buttons / B two picture tiles), 3 progress (A bar + "Question 1 of 4" / B dots), 4 end (A tick screen then "Set up {next plant}" / B close + short message). My picks: all A.
  - He also asked to "mock properly": next step is the same pop-up over real app screenshots (phone and laptop, light and dark), not grey boxes. `research_notes/solar-700/welcome-963/phone.png` and `laptop.png` are real screens to start from.
- origin/main = 705c1b4 (v0.78.172). Next free: **v0.78.173 / migration 0453**; ask control before pushing.

## Next
1. SOLAR-963: proper mock over real screens, get picks 1-4, then build. Reuse `StepForm` inside a `Dialog` (it already has Skip/Save, rate reuse, SumBox for battery size); the picture goes in tabs.jsx or app.jsx, CSS in index.html with `--dur-*`/`--ease-*` and `--shade-rgb` (reuse-check rules). Open it once per plant on the first reading (mark per plant in `prefs.firstSteps[plantId]`, same `stepMarks` linkedAt rule). New UI text goes to control first.
2. Header wording: "Plant removed", "Reconnected", "Couldn't refresh". Research, then numbered picks.

## Learned
- A tour/pop-up that waits for menus to close must retry on a timer; an effect alone never runs again after the menu closes (found on phone).
- `preview_evaluate` times out at 15 s; long click-through loops keep running in the page, so check the result in a second call.
- `ffmpeg -ss N -i rec.mp4 -vf "fps=1/2.4,scale=220:-1,tile=6x2"` makes a contact sheet of a recording to check every step at once.
- The auth user's `created_at` comes from the session (`data.session.user.created_at`); `useUser()` doesn't keep it now.

## Tools
- `tools/_fake.js`: `_steps`, `_stepsKeep` (plant ids left as saved), `_otherRate` (gives every plant but `?plant` a rate). The `_tour` mode is gone with the tour.

## State at handover
- Worktree `/Users/brynneprince/.t3/worktrees/prince-solar-web-app/t3-solar-700-redesign-2-04980cdd3191949f`, branch `t3/solar-700-redesign-24`, = origin/main plus this handover commit (unpushed; push with the next code change).
- Nothing running: preview server stopped by PID, preview tabs closed, public/ test files removed. Release clone removed.
- Plane: SOLAR-962 Done with proof. SOLAR-963 In Progress, comment with the new direction and open picks.

## Added by 25 (13 Dec)
- After 24's handover Brynne said of the prototype: "I like that a lot, the image is childish." Then: "Can we mock a few different styles". So the house/sun/pylon picture goes.
- 25 first sent four different pictures (power-flow boxes, icon + number, none, gradient line). Brynne: "No, I liked the interactive image, just want a few different styles". So keep Astra's scene and how it reacts; only the drawing style changes.
- `onboard-963/styles.html` now: the same scene in 1 Fine line, 2 Flat colour, 3 Glow, 4 Soft scene; question buttons + typed value move all four; Light toggle. Waiting on his pick.
- Real screens for the full mock: `onboard-963/phone-*.jpg`, `laptop-*.jpg` (v0.78.172, +test2, setup card showing).
- Decided since (13 Dec, Brynne): picture = 3D house in the app's line style (`onboard-963/mock.html` is the source; `states.html` shows every question); no home mark (Tesla-like: the house is the home); parts grey until asked; grid question first, off-grid skips rate; 5th question solar panels (count × W), its sub-line waits on his answer to control's 1-4; reserve 0-100 (B), not 0-50: change `wholeNum(v, 0, 50)` in app.jsx ~1009 when building; no lock on the reserve pill.
