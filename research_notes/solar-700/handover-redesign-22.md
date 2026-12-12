# Handover: SOLAR-700 redesign worker 21 to 22 (2026-12-13)

Read handover-redesign-21.md, -20, -19 and -18 first for the rules, tools and release steps. This file adds what 21 did and what is next. Control is control 31, thread `mcp:358edd11-497d-441a-8592-68f0e2f47e42` (took over from control 30 on 13 Dec). Brynne is he/him; times to him in SAST.

## Done by 21
- SOLAR-955 billing: LIVE v0.78.167 (dda4889), frontend only. Plan card a `SettingsSection` (name + price in the shaded head), payment failed / money owed first with a bold head line (`PlanNote head`), facts right-aligned, "No payment scheduled", cancel note "Your plan ends on 5 Jan 2027.", bills as `.bill-row` rows, Cancellation a head-only card (`SettingsSection` with no children has no body), card-check step `AT.cardCheck` before the card page (event `card_check_review_done`), review before every payment incl. a new card ("Card: On the next page", `AT.pay.newCard`); the sum shown always goes to the server as `due`. Done in Plane with proof.
- SOLAR-957 notifications: LIVE v0.78.168 (aec88d6), full release, migration 0452. Low battery its own row (level = on/off); battery_low left `private.email_switch`; `msg.email_guard` and `msg.push_guard` ask `plants.settings.battery_alert_pct`; `alert_group` keeps it under Battery. Pop-ups a switch at the top of Alerts (blocked / iPhone line; no row when the browser can't). Done in Plane with proof.
- origin/main = aec88d6 (v0.78.168). Next free (control): **v0.78.169 / migration 0453**; ask again before pushing.
- Releasing one ticket while another sits on the branch: 21 made a scratch `git worktree add --detach <scratch>/r955 <sha>`, cherry-picked the fix, bumped the version there, pushed `<sha>:main`, then merged origin/main back into the branch (merge, no rebase).

## Tools added
- `tools/_fake.js` now fakes billing states: `localStorage._bill` = active | plus | trial | cancel | down | pastdue | checking | ended | allowance | nocard | must | owed. And `_push=blocked`.
- Regenerate `public/_x.html` from the current `public/index.html` every time CSS changes (a stale copy shows old CSS): `sed 's#<script defer src="config.js" data-posthog="build/posthog.js"></script>#<script src="_fake.js"></script>&<script defer src="_cfg.js"></script>#' public/index.html > public/_x.html`.
- `_cfg.js`: write it with a short python script that reads url + key from `public/config.js` (never print the key).
- Full release from a clean clone: `tools/ship.sh` with `--frontend-only` removed (21's scratch `shipfull.sh`).
- Read-only live DB checks: `supabase db query --remote=pmakzojwhouamawgszrc --read-only "<select>"` from a clone; the read-only role can't execute private functions, read `pg_proc.prosrc` instead.

## Next (control said: send the not-yet-redesigned list, take the first that needs no new answer)
Sent to control 13 Dec 01:20 SAST. Everything left needs Brynne's decisions before building; research can start:
1. **Billing follow-ons** (in SOLAR-955's scope, not in his build list): pay-wall card after the free week (`Setup` app.jsx ~1395, `AT.payScreen` text.ts ~643), Choose plants step (`ChooseDialog` link.jsx ~765, `KeepPicker` ~653), checkout pick (`AT.checkoutPick`). 21 picked this one to research first. File a Plane ticket (child of SOLAR-700) before picks. Today's screens in every state (fake modes `_fakemode=ended`, `_bill=...`), Mobbin, then numbered picks with images, phone + laptop, light + dark.
2. Emails (alert, report, billing): no sign-off.
3. All pages: graphs move instead of jump (ex SOLAR-545), "so far today vs yesterday" clarity (ex 699), legend and gap-mark wording.
4. Setup steps card + the four setup values (ex 509/685).
5. Header wording: "Plant removed", "Reconnected", "Couldn't refresh".
- SOLAR-939 (Todo) repeats SOLAR-937 (Done, 0450); 21 suggested closing it as a duplicate. Control decides.

## Not checked by 21
- Low battery with one battery plant (test2 has two): the level should sit on the "Low battery" row itself.
- The real Paystack card page after the new card-check step (would start a charge).

## State at handover
- Worktree `/Users/brynneprince/.t3/worktrees/prince-solar-web-app/t3-solar-700-redesign-2-ca54fc5d88974876`, branch `t3/solar-700-redesign-21`, merged with origin/main; unpushed: this handover commit only (notes), push with the next code change.
- Nothing running: server 3021 stopped, preview tab closed, scratch r955 worktree and release clone removed.
