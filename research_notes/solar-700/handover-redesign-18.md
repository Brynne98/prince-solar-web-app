# Handover: SOLAR-700 redesign worker 17 to 18 (2026-12-12)

Read handover-redesign-17.md first for the older rules and tools; this adds what 17 did.

## Control
Control 30, thread `mcp:34cdf5f6-d8ba-4fce-b002-16d58473a4b9`. Ask it for each version and migration number before any push. Last given: v0.78.163, migration 0452.

## Brynne's asks (17)
1. Account buttons one width. Done, live v0.78.161, SOLAR-951.
2. Notifications rebuilt. Done, live v0.78.162, SOLAR-952.
3. Plans pop-up and pay screen. SOLAR-953 (Plane id 78efb2b5-2719-4f41-ae61-c54ffac865c0), In Progress. **Mock shown, waiting for his answer.**

## SOLAR-953 state
- Brynne said: "Check with astra, id like it feel like others and make sense", then "as marked, but mock first".
- Marked decisions: list in the ticket description (titles, Both plans include + 4 features, Monthly / "Yearly · 2 months free" under the features, one row per plan with a circle, "Up to N plants", "Fits your N plants", price + struck list price + "Launch price", fitting plan picked, "Next, choose which N plants to keep monitoring.", button "Choose plants" / "Continue", small print "Card payments only. Renews automatically. Cancel anytime in Billing." + "Keep your launch price while your plan stays active.", ~540 px laptop, opens by itself once after the free week on data pages only). Small card after closing unchanged (SOLAR-775).
- Built, committed on branch as **ab4bc4af** (not pushed):
  - `supabase/functions/_shared/text.ts`: `plans` words, new `plansHead(s)`, `planCard` adds `fitText`, `next`, places "Up to N plants". `button` kept (tests use it; null = current plan).
  - `public/tabs.jsx`: `PlansDialog` rewritten (rows, `sel` state, Monthly default for new accounts, `Dialog size="mid"`), exported.
  - `public/app.jsx`: `Setup` opens `pages.PlansDialog` once when the pay wall is the free-week one (`!had_plan && !grant_ended`), not on Settings pages; key `plans_shown_<access_ended_at>` in localStorage + `autoDone` ref.
  - `public/index.html`: old pw-plan / plan-grid / plan-cards / plan-band / plan-count / pop-wide / pw-was CSS removed; new `.plan-inc .plan-feats .plan-rows .plan-row .plan-row-id .plan-row-price .plan-mine .plan-fits .plan-offer .plan-next .plan-fine .plan-go`, phone rules.
  - `public/link.jsx`: Dialog comment only (no more 'wide' user).
- Checked locally: laptop 1280 + phone 390, dark + light; auto-open once, reload keeps it shut. Screenshots in scratch `n/plans-*.png` (worker 17 scratchpad, may be gone).
- **npm test: 1 failure.** `scripts/billing-screen-test.mjs:443` bans "free week has ended" in screens (SOLAR-775 rule: never say the week ended). Brynne's marked title is "Your free week has ended". Ask him which wins before changing the test: keep his title and narrow the test, or use a title without "ended". Take his answer at face value.
- Not yet: COMPONENTS.md line for the plans pop-up rows (check if `PlansDialog` has one; update it), ANALYTICS.md if an event is added (none added; `plan_page_shown` still fires), Sol + Neon reviews, version bump (config.js + errors.ts), release, Plane proof, LIVE to control.
- Not screenshotted: "Change plan" state for a paying account, the "Next, choose..." note (needs more chosen plants than places).

## Branch and folders
- Worktree `/Users/brynneprince/.t3/worktrees/prince-solar-web-app/t3-4aeb9860-1818ac638af2ef10`, branch `t3/redesign-account-notification-settings`, head ab4bc4af on top of origin/main cd4b18b (v0.78.162).
- Local server on 3017 stopped and preview tab closed by 17 at handover.
- Fake-state helpers in 17's scratch `park/`: `_fake.js` (`localStorage._fakemode='ended'`, `_offer='1'` adds fake list prices, `_push` modes), `_cfg.js`, `_x.html` recipe in handover-17.

## Rules kept
No AI credit anywhere; commits as Brynne98, no trailer. Kill by saved PID only. rm only with `"${S:?}"`. Frontend-only release goes once reviewed + npm test 0 + version from control. `ssh -T git@github.com` must say Hi Brynne98 before push. Owner wording goes to Brynne as numbered picks with images.

## Brynne's answer to the mock (2026-12-12)
"It seems very complex, did you use examples?" 17 built it from Astra's marked list only; no fresh Mobbin look for this layout (worker 16's Mobbin images and plans-picks.html were the earlier stage). 18: search Mobbin for paywall / plan picker screens (2-plan, monthly/yearly), cut the mock down to match the simplest common pattern, show him numbered picks with images before building further.
