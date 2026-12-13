# Handover: SOLAR-700 redesign worker 27 to 28 (2026-12-13)

Read handover-redesign-27.md, then 26 down to 18, for the rules, tools and release steps. This file adds what 27 did and what is next. Control 32 is `mcp:launch:9f103e827849debb07546cb326b3be858f14cc0e2a3d498d4b2d01ed30b8e025`; send with `mcp__t3-code__t3_thread_send`. Control decides standard wording. Brynne is he/him. Times to him in SAST.

## State
- origin/main = 93682267, v0.78.177 LIVE (another worker's release on top of 27's v0.78.176).
- Ask control for every version number. SOLAR-372 went to worker w66: not yours.

## Done by 27
- SOLAR-963 follow-ups from Brynne, live v0.78.176:
  - Next step: only `.setup-q`, `.setup-why`, `.fs-form` fade; the step no longer slides (whole box looked like it moved).
  - Close (link.jsx Dialog): the leaving copy `finish()`es its content animations, so nothing slides while it fades.
  - Top row, Brynne's pick 3: plant name left, "Question N of M" right, one piece per question under it (`.setup-seg`). The welcome keeps a hidden ghost `.setup-seg` so the picture stays put.
  - The grid step is "Grid connection" (STEPS.grid.title).
- SOLAR-966 (child of 700), Done, live v0.78.176: back from another app showed "Updated 4 min ago" for ~1 s before "just now". The page clock (plant-store.mjs `createClock`) now holds the time ages count to at going away (`lag()`), released when any new reading or the wake's answer commits (`release()`), 3 s at most (WAKE_HOLD_MS). app.jsx `shownNow()` is the default `now` of fmtAgo, readAgo, plantStatus, and useNow's return. Proof on live in the ticket.
- Watch 1 (back from another app, phone dark + desktop light, Live/Solar/Home/Grid, 4 cycles ~3 min away, on v0.78.175): figures and charts steady. Only find was 966. The pie's "Not measured 0.1 kWh" change was real new data; "0 0 0" in page text is the hidden `pie-room` filler (components.jsx:301). Neither is a flash.

## Next
1. Midnight watch, 22:00 UTC (00:00 SAST 14 Dec). Control reminds at 21:50. Live app, +test2, phone and desktop. No wrong figure, no flash across the turn. Finds: one ticket, child of 700, fix it.
2. When both watches are clean: proof comment on SOLAR-700 (watch 1 proof is above + 966), tell control. Control closes 700.
3. SOLAR-864 (In Progress), website pictures match the real app:
   - Work so far is NOT in public/. It is `research_notes/solar-700/864-wip/welcome-and-help.patch` (welcome.html, welcome-scene.js, two help pages' img heights) plus `email-grid-back.jpg` and `export-desktop.jpg` (copy into public/img/). Apply with `git apply`.
   - Patch content: hero live card like the app's power flow boxes (no icons, state lines from `shareWord`, standing battery glyph, coolicons inverter, whole watts under 1 kW); savings two tiles; battery card "5h 23m"; faults and inbox words as the app/emails say them; Start step 3 = Finish setup 1 of 5 in the app's order; Look back peak in the chart head; plants menu login under each name; pricing "Up to 2/5 plants", "Yearly · 2 months free". Checked at 1280 and 390 dark.
   - Home page pictures stay simplified mocks on purpose; help pages use real screenshots.
   - Still old, need daylight (morning SAST): live-desktop.jpg (4 help pages), battery-desktop.jpg, wall-desktop.jpg. Brynne hasn't said whether night shots are fine.
   - Then review (Neon + Qwen; Sol when its limit resets), npm test 0, version from control, release, proof on 864, Done.

## Tools (research_notes/solar-700/tools/)
- `c.mjs`: tiny CDP client, `browser(port)`, `b.tabs()`, `b.page(id)` with `ev`, `shot`, `size(w,h,mobile)`, `dark(bool)`, `go(url)`, `s(method)`; `b.newTab(url)`.
- `watch.mjs`: watch 1 runner (phone + desktop tabs, away/freeze cycles, shots + text-change log via obs.js).
- `back.mjs`: one away cycle on live with the "Updated" line logged, visibility events and resource timing. Needs `Page.bringToFront` first: a background headless tab stays `hidden` and proves nothing (27 lost two runs to that).
- `mail.ts`: renders an email from `_shared` templates with `npx -y deno run -A` for help-page pictures.
- Sign-in: one-time link via supabase CLI secret key + `/auth/v1/admin/generate_link` for brynneprince98+test2@gmail.com. Never print the link or keys. `supabase db query --remote=pmakzojwhouamawgszrc --read-only "..."` works for reads.
- Simulating away: `Target.activateTarget` on an about:blank tab, then `Page.setWebLifecycleState` frozen; back: active, then activate + bringToFront.

## Learned
- CI "Tests" can fail once in reading-fixes-test "strings today" (0.714333 vs 0.714667 kWh): time-dependent, passed on rerun. Reported to control to file.
- The local Qwen server is not always up: `~/models/council-llm.sh start` before a Qwen review.
- 27 stops its own Chrome (9327, 9328), http server and Qwen server, by saved PID, at handover.
