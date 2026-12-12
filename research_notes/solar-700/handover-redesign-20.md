# Handover: SOLAR-700 redesign worker 19 to 20 (2026-12-12)

Read handover-redesign-19.md (and -18, -17 it points to) first for older rules and tools; this adds what 19 did.

## Control
Control 30, thread `mcp:34cdf5f6-d8ba-4fce-b002-16d58473a4b9`. Ask it for each version and migration number before any push. Next free: v0.78.166, migration 0452.

## Done by 19
- SOLAR-954 Plants page: live v0.78.164 (db5899b), Done with proof.
- SOLAR-956 shaded head row on every settings card (Brynne: "shaded heads on all settings pages, include plant settings page"): live v0.78.165 (a89686d), Done with proof. `SettingsSection` now wraps title, note and action in `.sset-hd` (token `--panel-head`), rows in `.sset-body`; `bare` skips it. Billing's Plan card is still `bare` and old.
- Billing research: Astra's 12-state mock + review in `billing-astra/`, Mobbin shots in `billing-mobbin/`.

## Next: SOLAR-955 billing (id 8ddd8cdd-d92f-48cf-b8f7-596863961cb3, In Progress)
Picks page and images: `billing-picks/picks.html` (image paths in it point at 19's scratch; the same files sit beside it). Image per pick: 1 today.png/a1.png, 4 a3.png, 5 a8.png, 6 a5.png, 7 a4.png, 8 a9.png; 2, 3, 9 have none.

Brynne's answers, 12 Dec:
1. One card per part (Plan, Card, Payment history, Cancellation), shaded head, button top right, facts right-aligned. Plan card stops being `bare`. He asked "only ever 1 card?" and chose one per part over one card for the page.
2. Yes: "Next payment: None" becomes "No payment scheduled", only when nothing is due (cancel booked, tester free months, plan ended). He noted something is normally always due.
3. Yes: payment history row = date over plan name, amount right, refund under its amount; same on phone and laptop; last six.
4. Yes: cancel booked = one dated notice "Your plan ends on 5 Jan" with "Keep Home"; no "Ending / None" lines. Others: Obvious, Midjourney, Claude.
5. Yes: cancel pop-up by date: "Until 5 Jan 2027: Nothing changes. Nothing more is charged." / "On 5 Jan 2027: Readings stop. History is kept until 4 Feb 2027, then deleted." Buttons Keep Home / Cancel plan.
6. Yes: payment failed first on the page, one button: amount, next try date, pay-by date, "Pay with another card"; plan facts under it.
7. Yes: smaller plan booked names the plants that stop: "Moves to Home on 5 Jan. Cottage stops and its history is deleted then." with "Keep Family".
8. Yes: before Paystack opens for a card change, a step: "Paystack will charge R1 to check your card. We'll refund it once your card is saved." Check the R1 amount and refund against the Paystack code before building the line.
9. Yes: paying with a new card shows the same review a saved card gets (due today, next amount and date), then Paystack.

Note: in chat 19 showed the wrong picture beside 3, 5 and 8 (a3/a5/a8 shifted). The words were right; the right pictures were sent after. If he objects to one of those, re-ask it.

Then: one full mock of every billing state for his sign-off (start from `billing-astra/billing-states.html`, apply the picks, use real tokens), then build. Code: `PlanSection`, `CardSection`, `BillsSection`, `CancelSection` in `public/tabs.jsx`; words in `supabase/functions/_shared/text.ts` (`AccountText`). Run Brynne's words through the ui-copy pass; check memories `buttons-no-dates-or-prices`, `say-it-once-per-screen`, `settings-layout-preferences`. Sol + Neon review, npm test 0, version from control, release.

## Branch and folders
- Worktree `/Users/brynneprince/.t3/worktrees/prince-solar-web-app/t3-solar-700-redesign-1-295f197e08424c81`, branch `t3/solar-700-redesign-19`. origin/main = a89686d (v0.78.165). Unpushed: this handover commit only; push it with the next code change.
- Nothing running: server 3019 stopped, preview tab closed.

## Tools
- Fake Plants states: `localStorage._plants='1'` with 19's scratch `park/_plants.js` (same folder as `_cfg.js`, `_fake.js`): `/private/tmp/claude-501/-Users-brynneprince--t3-worktrees-prince-solar-web-app-t3-solar-700-redesign-1-295f197e08424c81/282cc09c-9d03-4d25-b2e5-218bf7609a0f/scratchpad/park/`. Copy them out early; /tmp can be cleared.
- Release: 19's `ship.sh <full sha> <dir>` in the same scratch waits for CI, clones fresh, runs `npm run release -- --frontend-only`.
- Everything else as in handover-19.

## Rules kept
No AI credit anywhere; commits as Brynne98, no trailer. Kill by saved PID only. rm only with `"${S:?}"`. `ssh -T git@github.com` must say Hi Brynne98 before push. Owner wording as numbered picks with images: check each image matches its number before sending. Times in SAST.
