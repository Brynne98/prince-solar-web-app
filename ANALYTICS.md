# Analytics and error reports

What the web app and the edge functions send to PostHog, and what the phone apps must
send so their data lands in the same place (SOLAR-423). PostHog holds usage events and
errors; there is no Sentry. Set up in `public/config.js` (web) and
`supabase/functions/_shared/errors.ts` (functions).

## One project, split by platform

PostHog project: EU cloud, host `https://eu.i.posthog.com`, project key `POSTHOG_KEY` in
`public/config.js` (public by design). Web, functions and phone apps all send here.

Every event and error carries:

| Property | Value |
|---|---|
| `app` | `prince-solar-hub` (the project is shared; filter on this) |
| `platform` | `web`, `ios`, `android` or `edge` (a function) |
| `app_version` | The release: `APP_VERSION`, e.g. `v0.49.7` |

The person is the Supabase user id (`auth.users.id`) and nothing else. Signed out, the
id is anonymous. Function events with no user use `edge:<function>`.

Never send an email, a name, a SunSynk login, a token, or a reading (power, energy,
battery, voltage) as a property. Error messages have email addresses masked before they
are sent. Every address the web app sends (`$current_url`, `$referrer`, an error's `page`,
an address inside an error message) is cut to host and path: no query, no `#` part (SOLAR-533).

## Event names

snake_case. The thing, then a past-tense verb: `plant_linked`, `theme_changed`.
A finished user action ends in `_done`: `sign_in_done`, `plant_kept_done`. Don't rename an
existing event: its history stays under the old name. A phone app sends the same name for
the same feature, so one chart covers every platform.

## Events today

Web (`public/*.jsx`):

| Event | Sent when |
|---|---|
| `screen_viewed` | A screen or tab opens (`screen`: the page id; Settings is `prefs`, `account`, `notifications`, `plants`, `billing`, `plans` since SOLAR-513) |
| `app_reloaded_for_update` | An app left open across a release reloaded itself into the new one (`from`, `to`: versions; `ok`: false when the page still loaded the old one). Sent after the reload (SOLAR-709) |
| `sign_up_done` | First sign-in of a new account (`method`, plus where they came from, below) |
| `sign_in_done` | Signed in (`method`: `password`, `google`) |
| `sign_out_done` | Signed out |
| `email_resend_done` | Confirm or reset email sent again |
| `password_reset_sent_done` | Asked for a reset link |
| `password_reset_done` | New password set from the link |
| `email_link_done` | Confirm or reset link's button tapped and accepted (`kind`: `signup`, `recovery`; SOLAR-586) |
| `password_change_done` | Password changed in Settings |
| `feedback_sent_done` | Feedback sent from the account menu (`page`, `image`). Never the message |
| `error_toast_shown` | A red toast showed (`page`: the tab, `error_id`: the PostHog id of a browser error reported in the last 2 minutes, or null). Never the toast text: it can name a plant (SOLAR-588) |
| `plant_linked` | SunSynk login linked, or a shared plant taken |
| `share_check_done`, `link_mode_picked`, `share_taken_email_done` | Linking steps |
| `plant_switched` | Another plant picked |
| `plant_pick_done` | Locked plants ticked to run (`from`: link, plants or upgrade, `count`, `of`: how many could be ticked, `plan`, `asked`: false when one plant started with no pop-up). Not sent since SOLAR-641 |
| `plant_change_refused_done` | The owner tried to untick a running plant; picks are final while a plan runs, fixed in the free week (`plan`) (SOLAR-583). Not sent since SOLAR-641 |
| `plant_swap_email_done` | "Email us" tapped under that refusal, to swap a plant by hand (`plan`). Not sent since SOLAR-641 |
| `plant_kept_done` | Plant kept from deletion. Not sent since SOLAR-641 |
| `plant_switch_done` | Chosen plants saved in the one plant pick, after its confirm when a plant goes out, or at once after a link when every new plant fits (`from`: plants, link, billing, upgrade; `going`, `coming`: how many; `state`) (SOLAR-641) |
| `checkout_pick_done` | The final plant choice made before a first plan, a restart or an upgrade is paid (`plan`, `count`) (SOLAR-641) |
| `plan_booked_done`, `plan_booking_cancelled` | A plan picked on a free plan, booked for its end; that booking cancelled (`plan`, `period`) (SOLAR-767) |
| `plan_link_opened` | A sign-up link opened (`status`: open, used, cancelled, expired, unknown; `plan`, `months`, `signed_in`). Never the token (SOLAR-768) |
| `plan_link_claimed_done` | A sign-up link used (`plan`, `months`; `started`: an inverter was linked already; `how`: `sign_up` or `asked`) (SOLAR-768) |
| `plan_link_refused_done` | A sign-up link not usable on that account (`result`: e.g. `paid`, `used`, `expired`) (SOLAR-768) |
| `plan_start_done` | A first plan or a restart paid (`plan`, `period`; the first one also where they came from, below) (SOLAR-641; an upgrade stays `upgrade_done`) |
| `renewal_paid_done` | An unpaid renewal paid by the owner, on Paystack's page (`plan`, `period`); once per payment, also when the webhook settled it first (SOLAR-644) |
| `owed_paid_done` | Money the owner's bank took back (a lost dispute), paid again by the owner on Paystack's page (SOLAR-683) |
| `plan_cancel_done` | Cancel plan booked (`plan`; `first`: a first charge after a free plan never paid, so it ended at once, SOLAR-767) (SOLAR-641) |
| `login_remove_done` | SunSynk login removed |
| `plant_settings_save_done` | Plant settings saved (field names only) |
| `grid_ask_answered_done` | A grid question answered in the strip under the header: `ask` `back` (on 7 days: "turn Uses the grid back on?", SOLAR-705) or `off` (off a day: "switched off or power cut?", SOLAR-796); `on` true = uses the grid (Turn on, Power cut), false = not (Keep off, I switched it off) |
| `head_strip_action_done` | The strip under the header's button pressed (`kind`: `reconnect`, `plants`) (SOLAR-872) |
| `setup_turn_on_done` | Setup card |
| `pay_wall_shown` | The pay screen shown: no plan, and the free week or the paid time is over (`plants`: plants ticked, `after`: `free_week` or `plan`; SOLAR-552) |
| `email_unsubscribe_done` | Unsubscribe pressed on `unsubscribe.html` (`kind`: the email choice, `reminders`; SOLAR-552) |
| `first_steps_hidden_done`, `first_steps_shown_done`, `first_steps_finished_done` | First steps card |
| `setup_opened_done` | Setup pop-up opened; `how`: `auto` (a plant's first reading) or `card` (Finish setup card) (SOLAR-963) |
| `past_day_viewed` | A past day picked on a chart (once per page load) |
| `live_day_retry_done` | Try again selected after a past day failed to load on Live. No date or readings sent. |
| `grid_view_done` | Grid tab tiles and breakdown switched between Imported and Exported (`view`: `imported`, `exported`) (SOLAR-889) |
| `wall_view_opened` | Full-screen power flow opened |
| `theme_changed` | Theme picked |
| `data_download_done` | CSV downloaded; `days`, `range` (7, 30, year, 365, custom; SOLAR-950) |
| `plan_page_shown`, `offer_pick_done`, `checkout_opened`, `pay_review_done`, `upgrade_done` | Choosing and paying for a plan |
| `card_check_review_done` | The step before Paystack's card page on Change card / Add card: `choice` continue or cancel, `card` saved or none (SOLAR-955) |
| `downgrade_done`, `plan_change_undone`, `extra_plants_done`, `yearly_switch_done` | Plan changes (`downgrade_done`: `plan`, `drop`, `interval` (SOLAR-675); `yearly_switch_done`: `plan`, `interval`: the same plan, sent when yearly is paid (beside `upgrade_done`) or monthly is booked (SOLAR-761); `extra_plants_done` not sent since SOLAR-641) |
| `start_keep_done` | The plants to keep ticked before a first plan with fewer places is paid (`plan`, `kept`; SOLAR-552). Not sent since SOLAR-641 |
| `pay_first_shown` | Cancel or downgrade asked for while a payment has failed: the pay-first pop-up (`plan`, `want`: cancel or downgrade). Not sent since SOLAR-641 |
| `keep_pick_done` | Keep pick saved in Billing's Choose plant(s) pop-up while a cancel or smaller plan is booked (`plan`, `room`). Not sent since SOLAR-641 |
| `card_change_done`, `website_plan_done`, `more_plants_email_done` | Billing |
| `notice_closed`, `notice_action_done` | Account cards on Live and in the bell (`kind` can be `past_due`, `owed`, `must_choose`, `trial`, `trial_ends_soon`, `free_ends_soon` or `cancel_soon`). Closing a mobile web Live strip also sends `notice_closed` with `login_refused`, `plant_gone`, `askOff`, `askBack` or `gridOff`. Only read-only grid questions can be closed. Closing one does not answer it. |
| `free_week_card_shown` | A free-week card shown, once a session each (`stage`: `price` on Live days 1 to 4, `ends_soon` on every page days 5 to 7; SOLAR-553). Its taps and closes are `notice_action_done` and `notice_closed` with `kind` `trial` or `trial_ends_soon` |
| `notification_opened` | A pop-up is tapped (`source`: `push`). It opens Live. The bell's rows open nothing since SOLAR-727 (`bell` until then, SOLAR-598). `alerts_page_opened`, `alerts_filter_done`, `alerts_read_all_done` went with the full Notifications page in SOLAR-598 |
| `alerts_unread_filter_done` | The bell's Unread switch is turned (`on`: true or false, SOLAR-727) |
| `email_pref_change_done`, `push_pref_change_done`, `push_enabled_done`, `push_disabled_done` | Notification settings |
| `battery_alert_level_done` | A plant's low battery level picked in Notifications (`on`: false for Off, `level`: the % picked, or null). The setting, never a reading (SOLAR-862) |
| `account_delete_done` | Account deleted |

Showcase (`public/welcome-track.js`, princesolarhub.co.za, SOLAR-472), no person:

| Event | Sent when |
|---|---|
| `screen_viewed` | The page opens (`stage`: `website`, `screen`: `welcome`, or a help or compare page's `<body data-screen>`: `alternative`, `feature_<topic>`, `help`, `help_<topic>`; SOLAR-216, SOLAR-490) |
| `website_section_viewed` | A section crosses the middle of the screen, once per visit (`section`: its id, e.g. `day`, `pricing`, `questions`) |
| `website_button_tapped` | `button`: `try_free`, `sign_in`, `see_pricing`, `get_home`, `get_family`; `section` it sits in, or `header` |

Functions (`track()` in `_shared/errors.ts`): `payment_failed`, `plan_cancelled`,
`account_email_sent_done` (SOLAR-641: a billing, free-week or history email from `billing.outbox` went out; `kind`: its outbox key, e.g. `receipt`, `payment_failed`, `trial_ended`, `history_deleted`. Since the switch-over it replaces `free_week_ended_email_sent_done`, `unpaid_*_email_sent_done`, `winback_email_sent_done` and the email side of `plan_cancelled`), `plants_linked_done` (SOLAR-584: a login or shared plant linked; `via`: login or share, `count`,
`seen_before`: plants that had their free week before this account was made and no other account
holds, the sign of an account deleted and made again), `plan_started_done` (SOLAR-584: a first
payment applied; `returning`: the account paid before and that plan ended, `days_since_plan`), `winback_resubscribed_done`, `winback_email_sent_done`, `need_a_hand_login_linked_done`,
`need_a_hand_email_sent_done` (`choose`: true for the SOLAR-567 version to a login whose plants
all wait to be chosen), `add_plant_reminder_email_sent_done` (SOLAR-474: the day-7 email to an account with no SunSynk login and no plant went out), `free_week_ended_email_sent_done` (SOLAR-475: the day-7 report that says the
free week has ended went out), `unpaid_reminder_email_sent_done` and `unpaid_last_email_sent_done`
(SOLAR-552: the two emails to an account with no plan, 14 and 27 days after its free week or
paid time ended, went out), `unpaid_deleted_email_sent_done` (SOLAR-559: the email after its
history was deleted went out). `sunsynk_calls_counted` (SOLAR-468): once a day from `poll` as
`edge:poll`, no person; yesterday's SunSynk calls, failed calls, calls per plant and slowest
poll run, from `private.sunsynk_calls` (0178). No user data.

Job checks (SOLAR-428, `job-check`, every 5 min from pg_cron, 0180) send no PostHog events since
SOLAR-711: each check's state is in `private.job_checks` (read by the admin health page, SOLAR-712)
and `error-alert` mails each failing one by name (SOLAR-758; DEPLOY.md, Paging). The checks:
`poll:s<n>`, `cron:<job>` (failed twice in a row, or missed; a failure carries the first 200
characters of pg_cron's message, emails masked), `vendor`.
`call:<fn>` (SOLAR-472): the last two answered timed calls to poll, notify, billing, history
or job-check were not 2xx, timed out, or had no answer 2 min past their
timeout. The cron jobs call through `private.call_fn` (0181), which keeps each pg_net
request id in `private.fn_calls`, joined to `net._http_response`. `signin-email`
(SOLAR-469): a sign-in email sent in the last hour was UNDELIVERABLE, REJECTED or EXPIRED
in Infobip's email logs (`INFOBIP_API_KEY`, `INFOBIP_BASE_URL`); recovers after a clean hour.
`kind-not-set-up:email` / `kind-not-set-up:push` (SOLAR-672, 0296, as `edge:notify-email` /
`edge:notify-push`): a kind with no `msg.kinds` row for that channel left rows nothing sends,
with `kinds` (kind, waiting, oldest).
`partitions:readings` / `partitions:strings` (0249, as `edge:ensure-partitions`): the table has
day partitions for fewer than 6 UTC days from today (made 7 ahead), with `days_covered`.
`error-mail` (SOLAR-758): a failing check's email has waited over 15 minutes unsent; it fails
Better Stack's heartbeat instead of being mailed.

### Where a signup came from (SOLAR-861)

`sign_up_done` and the first `plan_start_done` carry `utm_source`, `utm_medium`,
`utm_campaign`, `utm_content`, `utm_term`, `landing_page` (first website page of the visit,
path only) and `referrer_domain` (the site that sent them, host only; null for none or our
own). Sign-up also sets them once on the person as `first_<name>`, so every later event,
server ones too (`plants_linked_done`, `plan_started_done`), splits by source in a funnel.

How: `config.js` keeps them in `sessionStorage` on the website (`synsynk.source`, with an
anonymous id `aid`), `welcome-track.js` adds them as query keys (`utm_*`, `land`, `ref`, `aid`)
to every link into the app (also on middle click), and the app keeps them in `localStorage`
(signed out only; the newest arrival wins) until `plan_start_done` sends them. Sign-up claims
them for that user; a payment sends them, and drops them, only for the same user; a plain
sign-in drops an unclaimed one. A tag value with `@` is not kept, and `before_send` masks an
email in any text property. Both sites start PostHog on `aid`, so `identify()`
at sign-up joins the website visit to the user. A link straight into the app with `utm_*`
works too.

Funnel: `screen_viewed` (stage `website`) → `sign_up_done` → `plants_linked_done` →
`plan_started_done`, broken down by person property `first_utm_source` (or
`first_referrer_domain` for untagged visits).

Tag every link we place ourselves: `utm_source` = where it sits (`qr`, `poster`, `magazine`,
`facebook`, `google_ads`), `utm_campaign` = which one, lower case with `_`, e.g.
`https://princesolarhub.co.za/?utm_source=magazine&utm_campaign=estate_2026_12`. Emails go
to people already signed up, so they stay untagged.

Not sent on purpose: menu opens, hovers, day arrows after the first, chart series toggles.

## Errors

- Web: uncaught errors and failed promises go to PostHog error tracking (`$exception`),
  each message once per page load, at most 20 (`public/config.js`). PostHog reads the
  public `build/*.js.map` files to show the source lines.
- Web: an error with no code location (a thrown string, "Script error.") is grouped by its
  message (`$exception_fingerprint` `message:<text>`), so a new one opens a new issue (SOLAR-472).
- Web: a Supabase call that fails on the server (5xx, or a Postgres error other than a
  deliberate refusal: classes 22, 23, 28, P0 and 42501) is reported by `must()` in `data.jsx`
  through `reportServerError` in `config.js`, with `rpc` (RPC or table), `code` and `status`,
  and a message of the code plus at most 80 characters of the error text with quoted values,
  bracketed values and long numbers masked (SOLAR-533),
  one issue per RPC and code (`rpc:<name>:<code>`), at most 5 per page load. One 42501 is
  reported: "permission denied ..." to a signed-in user (status 403), which means a table or
  function right is missing (SOLAR-536). A 5xx from
  sign-in, sign-up or a reset request is reported as `rpc: auth` (often a failed sign-in
  email). 4xx refusals and no connection are not sent.
- Outside: Better Stack's job_check heartbeat (no beat: job-check, pg_cron or the database
  stopped) and its uptime check of the app's page (DEPLOY.md, Paging; SOLAR-711).
- Old app: the web app sends `x-app-version` with each call to our functions. A crash from a
  signed-in call of another release, or a PostHog issue whose `app_version` is older, is counted
  but never mailed on its own (SOLAR-711).
- Web: a page that throws while drawing shows "This page stopped working" with Reload
  (`PageBoundary`, `app.jsx`); the crash is reported with its component stack. A red toast
  sends `error_toast_shown` (SOLAR-588). No "Report this" link on either since SOLAR-588.
- Functions: anything a handler throws (`serve()` in `_shared/errors.ts`), with the
  signed-in user's id when the request has one.
- Functions, caught failures (SOLAR-336): a failure the code handles and carries on from
  calls `noteError(kind, error, {user, plant, ref, hourly})`. `serve()` sends them when the
  request ends, one `$exception` per kind with `kind`, `count`, `plant_ids` (up to 50) and
  `reference` (a payment reference), fingerprinted `<function>:<kind>` so each kind is its
  own issue. `hourly: true` kinds (SunSynk calls, Resend, email sweeps) go at most once an
  hour, kept in `app_config`; billing kinds go every time. Covered: billing (refunds,
  wrong currency or amount, payment not applied, disputes, webhook, daily run, pay),
  claim-share and link-sunsynk 502s (not a wrong password), poll, notify (retryable Resend
  errors as `resend_<status>`, emails given up as `email_failed`, push), history, SunSynk
  calls. History's give-ups (SOLAR-525) are once an hour and carry no `days`:
  `history_day_given_up` (a day that failed 3 tries; its plant) and `gap_day_given_up` (hole days
  that left the 14-day window unfilled; their count).
- Alerts: a new or reopened issue calls `error-alert` (PostHog webhook with the
  `x-alert-key` secret header, `ERROR_ALERT_KEY`), which emails admin@theronprince.co.za.
  "Web app errors jumped" emails admin@ from PostHog.
- `app_version` is the release. The functions' copy in `_shared/errors.ts` must match
  `public/config.js`; `npm test` fails when it doesn't.

## Phone apps (Expo)

Each app (iOS and Android from one codebase) must:

1. Use `posthog-react-native` with the same project key and host
   `https://eu.i.posthog.com`.
2. Register `app: 'prince-solar-hub'`, `platform: Platform.OS` (`ios` or `android`) and
   `app_version` (the app's version, same `vX.Y.Z` form) on start.
3. `identify(<Supabase user id>)` on sign-in, `reset()` on sign-out. No person properties.
4. Turn off autocapture and session replay. Send `screen_viewed` with `screen` by hand,
   using the web's screen names where the screen is the same.
5. Send the event from the table above for every feature it shares with the web. A
   phone-only feature gets a new name by the rule above, and a line in this file.
6. Turn on exception capture, and upload the Hermes source maps for each build with
   `posthog-cli`, tagged with `app_version`.
7. Never send the properties listed under "One project".
8. Name PostHog and what it collects in the store privacy labels (usage data, crash
   data, user id; not linked to identity beyond the account id).
