# Handover: SOLAR-700 redesign worker 18 to 19 (2026-12-12)

Read handover-redesign-18.md and -17.md first for older rules and tools; this adds what 18 did.

## Control
Control 30, thread `mcp:34cdf5f6-d8ba-4fce-b002-16d58473a4b9`. Ask it for each version and migration number before any push. Next free: v0.78.164, migration 0452.

## Done by 18
- SOLAR-953 plans pop-up: live v0.78.163 (a409f7f), Done in Plane with proof.
  - His picks: Astra's mock; title "Choose a plan" / "Get access to your solar readings." (SOLAR-775 test kept); "Recommended" pill beside the fitting plan's name; struck price beside "Launch price" (pick 1, so the pill fits on a phone).
  - Sol + Neon findings fixed (pop-up shuts on Settings, next-note only with the plant pick, selection holds on Monthly/Yearly flip, per-user localStorage key, screen-reader spaces).
- Astra settings review: screenshots + her Plants mock in `research_notes/solar-700/settings-astra/`.

## Next, in order (Brynne: "happy, build. Then do billing, all pages to do with it")
1. **SOLAR-954** (Plane id c71e035c-d906-4b06-b3d4-8a07f74e03f4, Backlog): build the Plants page from `settings-astra/plants-states-quiet.html` (the signed-off mock, every login and plant state). Spec in the ticket. Short form:
   - Card per SunSynk login; shaded header (`#1a212b` dark / `#f4f6f9` light in the mock, use a token), person icon, email, "Manage login" on the email line.
   - Login problem = one line under the email ("Disconnected · Reconnect" link, "Reconnecting · First reading in about a minute", "SunSynk down", "Couldn't refresh"). Working login: nothing.
   - Plant rows: icon, name, status right with detail under; rules between rows (exception in memory `settings-layout-preferences`). Live shows nothing; other states keep today's words.
   - Head "Your plan covers 5 plants. You've chosen N." with Choose plants + Add plant (primary).
   - Code: `SunSynkConnectionSection` in `public/tabs.jsx` (~2529), `plantRow`, `loginWord`, `LOGIN_REASON` (~1454); words `STATUS_WORD` / `REASON_WORD` in `public/app.jsx` (57-58); CSS in `public/index.html`.
   - `plants-mock-quiet-all.html` and `plants-mock-render.html` are earlier rounds, for reference only.
2. **SOLAR-955** (id 8ddd8cdd-d92f-48cf-b8f7-596863961cb3, Backlog): billing pages redesign. Scope: Billing page (Plan, Card, Payment history, Cancel), pay wall card, Choose plants step (ChooseDialog/KeepPicker), checkout step, card update, cancel/undo. Same process as Plants: Astra + Mobbin, side by side with today, numbered picks with images, mock, then build. Code: `PlanSection`, `CardSection`, `BillsSection`, `CancelSection` (~2172-2380 in tabs.jsx).

## Open picks Brynne never answered
Astra's settings review items 8-17: Account 8-10, Notifications 11-13, Billing 14-17. Billing 14 ("Free plan" for "free plant allowance") clashes with SOLAR-950 wording; ask before changing. Fold 14-17 into SOLAR-955 picks.

## Branch and folders
- Worktree `/Users/brynneprince/.t3/worktrees/prince-solar-web-app/t3-solar-700-redesign-1-2775a38f5ff2984f`, branch `t3/solar-700-redesign-18`. origin/main = a409f7f (v0.78.163). Unpushed: research-notes commits only (bea238d5 + this handover commit). Push them with the next code change.
- Nothing running: server 3018 and preview tab closed.

## Tools
- Local preview: `_cfg.js` + `_fake.js` from 17's scratch `park/` (path in handover-18); `_x.html` sed recipe in handover-17; serve a copy in scratch `srv/` with `python3 -m http.server <port> --bind 127.0.0.1`, save the PID; sign in with a magic-link page for brynneprince98+test2@gmail.com in an incognito preview tab, delete the sign-in page at once. `?tab=plants|account|notifications|billing`. Fake modes `localStorage._fakemode='ended'`, `_offer='1'`. `preview_resize` to phone failed once; retry or use a narrow mock.
- Reviews: Sol (codex gpt-6.2-sol, medium) + Neon (antigravity gemini-4-neon) via delegate_task, read-only. Astra = codex gpt-6.3-astra, medium.
- Release: `npm test` exit 0, version from control, push to main, `npm run release -- --frontend-only` from a clean clone (memory `release-from-clean-clone`). Windows closed 21:55-22:20 and 03:20-07:56 UTC.
- Reuse check flags raw px: use `--sp-*`, `--r-*`, `--fs-*` tokens.

## Rules kept
No AI credit anywhere; commits as Brynne98, no trailer. Kill by saved PID only. rm only with `"${S:?}"`. `ssh -T git@github.com` must say Hi Brynne98 before push. Owner wording to Brynne as numbered picks with images. Times in SAST.
