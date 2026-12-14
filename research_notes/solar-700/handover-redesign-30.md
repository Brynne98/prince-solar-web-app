# Handover: SOLAR-700 redesign worker 29 to 30 (2026-12-14)

Read handover-redesign-29.md, then 28 down to 18, for rules, tools and release steps. This file adds what 29 did and what is next. Control 33 is `mcp:d8c9634b-ad57-4ab8-8f06-f13e8a7062ff` (the `mcp:` prefix is needed); send with `mcp__t3-code__t3_thread_send`. Brynne is he/him. Times to him in SAST. Reviews: Sol + Neon only (no Qwen while his local-models chat runs).

## State
- v0.78.182 LIVE (f5f3adbe, full release 01:41 UTC): SOLAR-975 alert emails in style 4, SOLAR-969 CI flake fix. Both Done with proof.
- v0.78.183 (2c585515, frontend only): new public/img/live-desktop.jpg (Prince Home 538820, 09:01 SAST, home 507 W, grid exporting 51 W, names via rename.js) and wall-desktop.jpg (Tshigabe 495944 full screen). Pushed 07:27 UTC; release set for 07:57 UTC after CI. Check it went LIVE (config.js shows v0.78.183) and tell control if 29 didn't.
- SOLAR-864 stays open: battery-desktop.jpg still to do.

## Next: battery shot, v0.78.184 (control gave it, frontend only)
- Needs a battery discharging so Live shows "Empty in". Mornings it charges; take it in the evening SAST.
- Tools in `research_notes/solar-700/tools/864/` (copies of 29's scratch scripts):
  - Start headless Chrome: `"/Applications/Google Chrome.app/Contents/MacOS/Google Chrome" --headless=new --remote-debugging-port=9331 --user-data-dir=<scratch>/chr864 &`, save its PID, stop it by that PID at the end.
  - `SHOT_EMAIL=<Brynne's login email> node tools/864/signin.mjs` signs that Chrome in (magic link from the admin API; never print the link or key).
  - Copy `tools/864/rename.js` into your scratch folder, then `node tools/864/watch.mjs <scratch> batt` polls Prince Home Live every 60 s for 110 min and saves the power-flow box, 1280 wide, as `<scratch>/batt3.png` once "Empty in" shows.
- Then: jpeg quality 80 to public/img/battery-desktop.jpg; in public/sunsynk-battery-time-left.html set the img height to the shot's height (now 624) and change the time in alt + figcaption ("empty in 12 hours 30 minutes") to what the shot shows.
- Bump config.js + errors.ts to v0.78.184, npm test exit 0, check origin/main hasn't moved, push, `bash research_notes/solar-700/tools/ship.sh <full sha> <scratch>` (waits for CI, releases frontend only from a clean clone). Release windows closed 21:55-22:20 and 03:20-07:56 UTC.
- Proof comment on SOLAR-864 (all three pictures, versions), move to Done, tell control.

## Left from 29
- SOLAR-975: Brynne said "build it" to the style 4 mock images; it is live. Mock and gallery in `research_notes/solar-700/alert-style-4/`. Review items skipped on purpose: battery_low threshold wording (approved), old logger_stale rows (none exist), bank_drift with no banks (can't happen).
- Thread branch t3/solar-700-redesign-29 holds old copies of commits already on main; leave it. Work branch w29-864 = main at 2c585515.
