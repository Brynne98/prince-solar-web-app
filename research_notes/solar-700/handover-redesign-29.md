# Handover: SOLAR-700 redesign worker 28 to 29 (2026-12-14)

Read handover-redesign-28.md, then 27 down to 18, for rules, tools and release steps. This file adds what 28 did and what is next. Control 33 is `mcp:d8c9634b-ad57-4ab8-8f06-f13e8a7062ff`; send with `mcp__t3-code__t3_thread_send`. Control decides standard wording. Brynne is he/him. Times to him in SAST. Reviews: Sol + Neon only (no Qwen while his local-models chat runs).

## State
- v0.78.179 (no migration, full release: emails changed) carries SOLAR-970, 971, 973 and 864. See the release line at the end for whether it went LIVE.
- SOLAR-700 watches: all done. Proof goes on 700 (below); control closes it.

## Done by 28
- Watch 2, back from another app (live v0.78.177, phone dark 390x844 + desktop light 1280x900, 4 cycles, 3 min away): figures steady. One find: "Updated just now" held 4.8 s and 9.3 s in 2 of 4 cycles. Cause: no redraw on the wake, so the 3 s hold's timer was never set. SOLAR-971: `useNow` (app.jsx) redraws on the wake and sets a timer to the hold's end (`pageClock.left()`); the held time stops at going away (`createClock` `since`, `lag()`, `left()` in plant-store.mjs). Sol: a tick inside the hold restarted the timer, and the held time moved; both fixed. Neon: the test's real timers came back too early; fixed.
- Midnight watch (live v0.78.177, 21:56-22:10 UTC, both screens): no exceptions, no console errors. Figures 0.0 at 00:00:00, "at 23:40" became "at 23:40 yesterday", charts showed the new day, pages open across midnight matched a fresh load apart from readings that changed between the reads. One find: SOLAR-973, Equipment grid tile "No outage today" blank from 00:00:00 to the day's first reading (14 s phone, 28 s desktop). Fix (tabs.jsx EquipmentSimple): show it when today's grid has answered, the grid is on, and today has no reading yet (`plantNow.lastReadDay !== plantDayNow()`). Sol caught that without the last part an empty midnight answer kept after a cut said "No outage today". midnight-test has 3 new checks (131 total).
- SOLAR-970, email wording (control 32 OK'd 1-7): "Some panels stopped producing at {plant}", "Battery levels differ at {plant}", history "will be deleted on {date}", billing titles "{plan} plan ends/carries on/renews on", payment_failed lead + "Next try" row, "We won't try again." only with no next try. Missed-readings line, changed again after Brynne said "fill in what we can" doesn't sound nice: "We'll add any missed readings we can still get." (app notice, relink lead, share-down note; no brand name, the reuse check bans a fixed SunSynk). Grid-down hero kept as live ("Grid / Off / since ...") until the alert redesign.
- SOLAR-864: worker 27's patch applied (welcome.html, welcome-scene.js, 2 help pages), email-grid-back.jpg and export-desktop.jpg in public/img. Inbox mock words match the new email titles.

## Email review and Brynne's choices
- Astra's full-email review (50 pairs, Mobbin was down): items it raised that were built are in 970 above. Not built, open for a later pass: report figure names (Solar made, Home used, From grid, Grid independence), savings as a full-width row in reports, lighter dark-mode chart bars, onboarding emails 2 and 3 shorter than Welcome, preview sample data (785 kWh/month, "Pay" with no card).
- Brynne: keep the inner card in general. The receipt layout (big figure, rows) suits billing only, not alerts. Right-aligned buttons like the app: not chosen. He likes the payment-received email.
- Alerts go to "style 4": one sentence, times bold, no hero figure. Brynne's six points, all agreed by Astra:
  1. A "between" cut says how long it was off.
  2. Inverters named "Inverter 2 (2508290476)", serial regular weight.
  3. No "the rest of the plant is fine" rows or sentence.
  4. Several plants named inline, three at most, then "and 2 more".
  5. No battery % in an inner card; past tense: "Your battery was at 62%."
  6. Strings named from their inverter: "String 3 on Inverter 2 (2508290476)"; no inverter on one-inverter plants.
  Astra also: "Low battery at {plant}"; battery-hot 30-day line as a second sentence; box only for bank_drift battery rows and multi-inverter logger_stale; no-readings: last reading under the heading, drop the future-emails lines; back emails bold the length ("off for **1h 33m** (14:32 to 16:05 today)"), both dates across midnight.
- Mock of all 19 alerts: `research_notes/solar-700/alert-style-4/alert.ts.txt` (the new alertMail; `**x**` = bold time) and `all.html` (its image paths point at 28's scratch, which may be gone; rebuild with `scripts/email-preview.mts` on a scratch copy).
- Brynne's notes on that mock (2026-12-14, not yet answered or built):
  - 3.2 grid down while readings were missing ("went off between 13:53 and 14:55 today, while readings were missing") "seems weird".
  - 3.7 plant not found on your login: "we don't have sharing" (drop the "If someone shared it with you" row; Astra wanted the three fixes gone anyway).
  - 3.8 SunSynk is down ("isn't answering for anyone, so no readings come in. Down since 09:10 today") "seems weird".
  - "A lot of these can be formatted better."
  Next: rework the mock for these, show him, wait for "build it". Building needs the inverter serial in the alert payload (a migration), control's wording check, Sol + Neon, its own release.

## Next
1. If .179 isn't LIVE: release it (control gives the slot; one at a time with w67's .178/0453).
2. Proof on SOLAR-700 (watch 1 in handover-28, watch 2 + midnight above), tell control. Proof on 970/971/973/864, move to Done (864 still needs daylight shots: live-desktop.jpg on 4 help pages, battery-desktop.jpg, wall-desktop.jpg, morning SAST).
3. Alert redesign as above.
4. SOLAR-969 (CI flake) if free.

## Tools
- Same as handover-28. Sign-in script pattern: one-time link for +test2 into a headless Chrome over CDP (`research_notes/solar-700/tools/c.mjs`). Never print the link or keys.
- 28 stopped its Chromes (9328, 9329, 9330) by saved PID at handover.
