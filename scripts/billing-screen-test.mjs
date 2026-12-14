// Billing screen tests (SOLAR-641): the pick, plans and confirm rules the SQL state test cannot
// reach, run on the app's modules (scripts/app-modules.mjs) with made-up account
// states in api_account_state's shape.
//   node scripts/billing-screen-test.mjs        exit 1 on any failure
import { readFileSync } from 'node:fs';
import { browser, loadApp } from './app-modules.mjs';

const root = new URL('..', import.meta.url);
browser();
let accountAnswer = () => null; // what api_account_state returns
globalThis.sbStub = { rpc: async (fn) => ({ data: fn === 'api_account_state' ? await accountAnswer() : null, error: null }) };
const ctx = await loadApp();

const plant = (id, o = {}) => ({ plant: id, name: 'Plant ' + id, chosen: false, purged: false, logins: ['L1'], claimed: false, kept_elsewhere: false, ...o });
const prices = [
  { plan: 'home', name: 'Home', places: 2, interval: 'month', amount_minor: 4900, currency: 'ZAR' },
  { plan: 'home', name: 'Home', places: 2, interval: 'year', amount_minor: 49000, currency: 'ZAR' },
  { plan: 'family', name: 'Family', places: 5, interval: 'month', amount_minor: 9900, currency: 'ZAR' },
  { plan: 'family', name: 'Family', places: 5, interval: 'year', amount_minor: 99000, currency: 'ZAR' },
];
// free_places, choose_places and each plant's may_start and week_used_elsewhere: the server's
// (screen_state, SOLAR-794, SOLAR-820; scripts/sql/billing-state-tests.sql S10, O6), filled here as it sends them
const acct = (o = {}) => {
  const a = { state: 'active', plan: 'home', interval: 'month', places: 2, open: 1, may_choose: true, prices,
    logins: [{ id: 'L1', username: 'me@example.com' }], plants: [], ...o, free_places: o.free_places ?? o.open ?? 1 };
  const week = a.state === 'none' || a.state === 'trialing';
  a.choose_places = o.choose_places ?? (week ? a.trial_places : a.places);
  a.plants = a.plants.map(p => ({ week_used_elsewhere: week && !!p.trial_used_elsewhere,
    may_start: !p.chosen && !p.deleting && !(week && p.trial_used_elsewhere), ...p }));
  return a;
};
const ids = (groups) => groups.flatMap(g => g.plants.map(p => p.plant_id));

const cases = [];
const test = (name, fn) => cases.push({ name, fn });
const eq = (got, want) => { if (JSON.stringify(got) !== JSON.stringify(want)) throw new Error('got ' + JSON.stringify(got) + ', want ' + JSON.stringify(want)); };

// ---- 1: a plant whose history was deleted stays choosable -------------------------------
test('pickers list a purged plant that is not chosen (fix 1)', () => {
  const a = acct({ plants: [plant(1, { chosen: true }), plant(2, { purged: true })] });
  eq(ids(ctx.pickLogins(a, 'choose')), [1, 2]);
  eq(ids(ctx.pickLogins(a, 'checkout')), [1, 2]);
  eq(ids(ctx.pickLogins(a, 'keep')), [1]);
});
test('after a payment the pick opens for a purged plant waiting (fix 1)', () => {
  eq(ctx.pickWaiting(acct({ plants: [plant(1, { chosen: true }), plant(2, { purged: true })] })), true);
  eq(ctx.pickWaiting(acct({ plants: [plant(1, { chosen: true })] })), false);
});

// ---- 3: nothing to list: no pick, it goes on with none -----------------------------------
test('ended account with no login: checkout goes on with no pick (fix 3)', () => {
  const a = acct({ state: 'ended', plan: null, interval: null, logins: [], plants: [] });
  eq(ctx.planStep(a, prices[0]), { mode: 'checkout', pick: false });
});
test('a smaller plan with nothing chosen: no keep pick (fix 3)', () => {
  const a = acct({ plan: 'family', places: 5, plants: [plant(1)] });
  eq(ctx.planStep(a, prices[0]), { mode: 'keep', pick: false });
  eq(ctx.planStep(acct({ plan: 'family', places: 5, plants: [plant(1, { chosen: true })] }), prices[0]), { mode: 'keep', pick: true });
});
test('plants to list: the checkout pick opens', () => {
  eq(ctx.planStep(acct({ state: 'ended', plan: null, plants: [plant(1)] }), prices[0]), { mode: 'checkout', pick: true });
});

// ---- SOLAR-781: a link turns on every new plant that fits; the pick only when they don't ----
test('plan: new plants that fit all go on, no pick (SOLAR-781)', () => {
  const a = acct({ places: 5, chosen: 1, open: 4, plants: [plant(1, { chosen: true }), plant(2), plant(3)] });
  eq(ctx.linkPick(a, [2, 3]), { on: [2, 3], pick: [] });
});
test('plan: more new plants than open places: the pick, nothing on yet (SOLAR-781)', () => {
  const a = acct({ places: 2, chosen: 1, open: 1, plants: [plant(1, { chosen: true }), plant(2), plant(3)] });
  eq(ctx.linkPick(a, [2, 3]), { on: [], pick: [2, 3] });
});
test('free week: fits the free places, a used plant stays off and is not counted (SOLAR-781)', () => {
  const a = acct({ state: 'none', places: 0, open: 0, trial_places: 5, chosen: 0, free_places: 5,
    plants: [plant(2), plant(3, { trial_used_elsewhere: true })] });
  eq(ctx.linkPick(a, [2, 3]), { on: [2], pick: [] });
  const t = acct({ state: 'trialing', places: 0, open: 0, trial_places: 2, chosen: 1, free_places: 1,
    plants: [plant(1, { chosen: true }), plant(2), plant(3)] });
  eq(ctx.linkPick(t, [2, 3]), { on: [], pick: [2, 3] });
  const u = acct({ state: 'trialing', places: 0, open: 0, trial_places: 2, chosen: 1, free_places: 1,
    plants: [plant(1, { chosen: true }), plant(4, { trial_used_elsewhere: true }), plant(2), plant(3)] });
  eq(ctx.linkPick(u, [4, 2, 3]), { on: [], pick: [2, 3] }); // the used plant is not ticked first
});
test('no place free, a plant being deleted, or no choosing: nothing on, no pick (SOLAR-781)', () => {
  eq(ctx.linkPick(acct({ places: 1, chosen: 1, open: 0, plants: [plant(1, { chosen: true }), plant(2)] }), [2]), { on: [], pick: [] });
  eq(ctx.linkPick(acct({ places: 2, chosen: 0, open: 2, plants: [plant(2, { deleting: true }), plant(3)] }), [2, 3]), { on: [3], pick: [] });
  eq(ctx.linkPick(acct({ may_choose: false, plants: [plant(2)] }), [2]), { on: [], pick: [] });
  eq(ctx.linkPick(null, [2]), { on: [], pick: [] });
});
test('the pick after a link saves with no confirm (SOLAR-781)', () => {
  eq(ctx.pickNext('choose', [], [2], 'link'), 'save');
  eq(ctx.pickNext('choose', [], [], 'link'), 'close');
  eq(ctx.pickNext('choose', [1], [2], 'link'), 'confirm'); // a plant going is always confirmed
});
test('Choose plants shows only when a choice exists (SOLAR-781, SOLAR-700 #13)', () => {
  eq(ctx.mayPick(acct({ places: 2, chosen: 2, open: 0, plants: [plant(1, { chosen: true }), plant(2, { chosen: true })] })), true); // turn one off
  eq(ctx.mayPick(acct({ places: 1, chosen: 0, open: 1, plants: [plant(1)] })), true);
  eq(ctx.mayPick(acct({ places: 0, chosen: 0, open: 0, plants: [plant(1)] })), false);
  eq(ctx.mayPick(acct({ plants: [] })), false);
  eq(ctx.mayPick(acct({ places: 1, chosen: 0, open: 1, plants: [plant(1, { deleting: true })] })), false);
  eq(ctx.mayPick(acct({ state: 'trialing', trial_places: 5, chosen: 0, free_places: 5, plants: [plant(1, { trial_used_elsewhere: true })] })), false);
  eq(ctx.mayPick(acct({ may_choose: false, plants: [plant(1, { chosen: true })] })), false);
  eq(ctx.placesFree(acct({ state: 'trialing', trial_places: 5, chosen: 2, open: 0, free_places: 3 })), 3); // the server's count
  // the locked-plants screen: only turning one on counts; a kept seat with no place free hides it
  eq(ctx.mayPick(acct({ places: 1, chosen: 1, open: 0, plants: [plant(1, { chosen: true }), plant(2)] }), true), false);
  eq(ctx.mayPick(acct({ places: 2, chosen: 1, open: 1, plants: [plant(1, { chosen: true }), plant(2)] }), true), true);
});

// ---- 12, SOLAR-798: only a plant stopping is confirmed ---------------------------------
test('starting a plant saves at once, stopping one asks first (SOLAR-798)', () => {
  eq(ctx.pickNext('choose', [], [2]), 'save');
  eq(ctx.pickNext('choose', [1], []), 'confirm');
  eq(ctx.pickNext('choose', [1], [2]), 'confirm');
  eq(ctx.pickNext('choose', [], []), 'close');
});
test('the checkout pick confirms a chosen plant going, not a plant coming (fix 12)', () => {
  eq(ctx.pickNext('checkout', [1], [2]), 'confirm');
  eq(ctx.pickNext('checkout', [], [2]), 'done');
  eq(ctx.pickNext('keep', [1], []), 'done');
});
test('stopping a plant warns its history is deleted, now and for good (SOLAR-798)', () => {
  const a = acct({ plants: [plant(1, { chosen: true }), plant(2, { chosen: true }), plant(3, { chosen: true, kept_elsewhere: true }), plant(4)] });
  const t = (g, c = []) => { const x = ctx.AccountText.switchConfirm(a, g, c); return [x.title, ...x.lines, x.button, x.danger]; };
  eq(t([1]), ['Stop reading Plant 1?', 'All of its history is deleted now. This can\'t be undone.', 'Stop and delete', true]);
  eq(t([1, 2]), ['Stop reading Plant 1 and Plant 2?', 'All of their history is deleted now. This can\'t be undone.', 'Stop and delete', true]);
  eq(t([3]), ['Stop reading Plant 3?', 'Plant 3 stops. Another account keeps its history; you lose access to it.', 'Stop reading', false]);
  eq(t([1, 3]), ['Stop reading Plant 1 and Plant 3?', 'Plant 3 stops. Another account keeps its history; you lose access to it.',
    'All of Plant 1\'s history is deleted now. This can\'t be undone.', 'Stop and delete', true]);
  eq(t([1], [4]), ['Stop reading Plant 1?', 'All of its history is deleted now. This can\'t be undone.', 'Plant 4 starts now.', 'Switching often slows history loading.', 'Stop and delete', true]);
});

// ---- 13: the switch decides every row; a move takes its interval (SOLAR-675) -------------
test('running monthly plan, yearly view: every plan yearly (SOLAR-675)', () => {
  const rows = ctx.planRows(acct(), 'year');
  eq(rows.map(r => r.plan + ':' + r.interval), ['home:year', 'family:year']);
});
test('a booked move to a smaller plan on the other interval names it (SOLAR-675)', () => {
  const s = { ...acct({ plan: 'family', plan_name: 'Family', interval: 'month' }), time_zone: 'Africa/Johannesburg', locale: 'en-ZA',
    next_plan: 'home', next_plan_name: 'Home', next_interval: 'year', period_end: '2026-12-31T08:00:00Z', plants: [] };
  eq(ctx.AccountText.bookedChange(s).text, 'Moves to Home yearly on 31 Dec 2026.');
  eq(ctx.AccountText.bookedChange({ ...s, next_interval: 'month' }).text, 'Moves to Home on 31 Dec 2026.');
});
test('a move monthly to yearly says the year starts now; yearly to monthly says monthly later (SOLAR-675)', () => {
  const s = { ...acct(), time_zone: 'Africa/Johannesburg', locale: 'en-ZA' };
  const q = { kind: 'upgrade', plan: 'family', plan_name: 'Family', places: 5, currency: 'ZAR', offer: 'launch' };
  eq(ctx.AccountText.quoteReview(s, { ...q, interval: 'year', starts_now: true, due_minor: 95681, next_amount_minor: 99000,
    next_at: '2027-12-11T08:00:00Z' }).lines, ['A year from today, less the unused days of your plan.', 'Then R990 a year from 11 Dec 2027.']);
  eq(ctx.AccountText.quoteReview(s, { ...q, interval: 'month', starts_now: false, due_minor: 36301, next_amount_minor: 9900,
    next_at: '2027-12-01T08:00:00Z' }).lines, ['For the days left until your next payment.', 'Then R99 a month from 1 Dec 2027.']);
});
test('the same plan: monthly to yearly is paid now with no pick, yearly to monthly is booked (SOLAR-761)', () => {
  const year = ctx.planRows(acct(), 'year').find(r => r.plan === acct().plan), month = ctx.planRows(acct(), 'month').find(r => r.plan === acct().plan);
  eq(ctx.planStep(acct({ interval: 'month' }), year), { mode: 'year', pick: false });
  eq(ctx.planStep(acct({ interval: 'year' }), month), { mode: 'interval', pick: false });
});
test('the same plan yearly: the upgrade wording, never "Move to" the plan it has (SOLAR-761)', () => {
  const s = { ...acct({ plan: 'home', interval: 'month' }), time_zone: 'Africa/Johannesburg', locale: 'en-ZA' };
  const r = ctx.AccountText.quoteReview(s, { kind: 'upgrade', plan: 'home', plan_name: 'Home', places: 2, currency: 'ZAR', offer: 'launch',
    interval: 'year', starts_now: true, due_minor: 45681, next_amount_minor: 49000, next_at: '2027-12-11T08:00:00Z' });
  eq([r.title, r.due, r.button], ['Pay yearly', 'R456.81', 'Pay']);
  eq(r.lines, ['A year from today, less the unused days of your plan.', 'Then R490 a year from 11 Dec 2027.']);
  // the plan's last day: nothing comes off, so no "less" (SOLAR-826)
  eq(ctx.AccountText.quoteReview(s, { kind: 'upgrade', plan: 'home', plan_name: 'Home', places: 2, currency: 'ZAR', offer: 'launch',
    interval: 'year', starts_now: true, due_minor: 49000, next_amount_minor: 49000, next_at: '2027-12-06T08:00:00Z' }).lines,
    ['A year from today.', 'Then R490 a year from 6 Dec 2027.']);
  const bill = { kind: 'upgrade', plan: 'home', plan_name: 'Home', interval: 'year', amount_minor: 45681, currency: 'ZAR',
    paid_at: '2026-12-11T08:00:00Z', refunded_minor: 0 };
  eq(ctx.AccountText.billRow(s, { ...bill, starts_now: true }).what, 'Home, yearly');
  eq(ctx.AccountText.billRow(s, { ...bill, plan_name: 'Family', starts_now: false }).what, 'Family, upgrade');
});
test('no plan running: the view decides every row', () => {
  eq(ctx.planRows(acct({ state: 'ended', plan: null }), 'year').map(r => r.plan + ':' + r.interval), ['home:year', 'family:year']);
});

// ---- SOLAR-767: the free plan, its end and a plan booked for it ---------------------------
const free = (o = {}) => acct({ plan: null, plan_name: null, interval: null, places: 5, chosen: 3, linked: 3, fit_all_plan: 'family', time_zone: 'Africa/Johannesburg',
  locale: 'en-ZA', currency: 'ZAR', free_until: '2027-06-02T10:00:00Z', may_delete: true, at: '2027-05-20T10:00:00Z', plants: [1, 2, 3].map(i => plant(i, { chosen: true })), ...o });
const A = () => ctx.AccountText;
test('free plan: its name and its end', () => eq([A().planTitle(free()), A().planStatus(free())], ['Free plant allowance', 'Free until 2 Jun 2027']));
test('free plan: the end in the account\'s own time zone', () => eq(A().planStatus(free({ free_until: '2027-06-01T22:30:00Z' })), 'Free until 2 Jun 2027'));
test('free plan with no end: no date', () => eq(A().planStatus(free({ free_until: null })), null));
test('free plan: Start, not Move', () => eq(prices.map(p => A().planCard(free(), p).button), ['Start Home', 'Start Home', 'Start Family', 'Start Family']));
test('a booked plan: its line, its card, Start for the rest', () => {
  const s = free({ booked: { plan: 'home', plan_name: 'Home', interval: 'year', amount_minor: 49000, from: '2027-06-02T10:00:00Z' } });
  eq([A().bookedChange(s), A().planStatus(s)], [{ text: 'Home, yearly, from 2 Jun 2027.', button: 'Cancel plan' }, 'Free until 2 Jun 2027']);
  eq(prices.map(p => A().planCard(s, p).button), ['Start Home', null, 'Start Family', 'Start Family']);
  eq(ctx.cardAction({ ...s, card: { last4: '1' } }), 'Change card');
});
test('booking: the review says from when, nothing due', () => eq(A().quoteReview(free(), { kind: 'booked', plan: 'home', plan_name: 'Home', places: 2, interval: 'month',
  due_minor: 0, next_amount_minor: 4900, next_at: '2027-06-02T10:00:00Z', currency: 'ZAR' }), { title: 'Start Home', due: null, lines: ['R49 a month from 2 Jun 2027.'], button: 'Start Home' }));
test('booking: the pick only when more plants are chosen than it has', () => {
  eq(ctx.planStep(free(), prices[0]), { mode: 'book', pick: true });
  eq(ctx.planStep(free(), prices[2]), { mode: 'book', pick: false });
  eq([A().keepPick(free(), 'Home', 2).note, A().keepPick(free(), 'Home', 2).button], ['The others stop on 2 Jun 2027.', 'Start Home']);
});
test('the Live notice: 14 and 2 days, closed apart', () => {
  const n = (d) => A().notices(free({ free_ends_soon: d }))[0];
  eq([n(14).title, n(14).body, n(14).button], ['Your free plant allowance ends on 2 Jun 2027', 'Readings, alerts and reports stop then. For your plants: Family, R99 a month.', 'See plans']);
  if (n(14).closable === n(2).closable) throw new Error('one close for both');
  eq(A().notices(free()).length, 0);
});
test('the emails before and at the end', () => {
  const m = A().mail({ key: 'free_ends_soon', state: free() });
  eq([m.subject, m.parts[0].lead], ['Your free plant allowance ends on 2 Jun 2027', 'Readings, alerts and reports stop then. For your plants: Family, R99 a month.']);
  eq(A().mail({ key: 'free_ends_soon', state: free({ fit_all_plan: null }) }).parts[0].lead, 'Readings, alerts and reports stop then.');
  const e = A().mail({ key: 'free_ended', state: free({ state: 'ended', free_until: null, at: '2027-06-02T11:00:00Z', history_kept_until: '2027-07-02T10:00:00Z',
    plants: [plant(1, { chosen: true, delete_at: '2027-07-02T10:00:00Z' })] }) });
  eq([e.subject, e.parts[0].lead], ['Your free plant allowance has ended', 'Readings have stopped. History is kept until 2 Jul 2027.']);
});
test('ended: the free plan named', () => {
  const s = free({ state: 'ended', grant_ended: true, access_ended_at: '2027-06-02T10:00:00Z', plants: [] });
  eq([A().planStatus(s), A().payScreen(s).title], ['Free plant allowance ended on 2 Jun 2027', 'Your free plant allowance has ended']);
});
test('cancelling a paid plan while a longer free one runs', () => {
  const s = free({ plan: 'home', plan_name: 'Home', period_end: '2027-01-02T10:00:00Z', free_after: { until: '2027-06-02T10:00:00Z', places: 3 }, if_cancelled_delete_at: '2027-07-02T10:00:00Z' });
  eq(A().cancelDialog(s).steps[1], ['On 2 Jan 2027', 'Home ends. You can still monitor up to 3 plants for free, until 2 Jun 2027.']);
  eq(A().bookedChange({ ...s, cancel_at: s.period_end }).text, 'Your plan ends on 2 Jan 2027. You can still monitor up to 3 plants for free, until 2 Jun 2027.');
  eq(A().bookedChange({ ...s, cancel_at: s.period_end, free_after: { until: null, places: 4 } }).text, 'Your plan ends on 2 Jan 2027. You can still monitor up to 4 plants for free, with no end date.');
  // the short form when nothing goes on for free (SOLAR-955)
  eq(A().bookedChange({ ...s, free_after: null, cancel_at: s.period_end }).text, 'Your plan ends on 2 Jan 2027.');
});
test('Billing: places by where they come from, and the next payment (SOLAR-949)', () => {
  const s = free({ plan: 'home', plan_name: 'Home', amount_minor: 4900, next_charge_at: '2027-01-02T10:00:00Z', plan_places: 2, given_places: 3 });
  // the server's counts as sent, nothing worked out here: no plan places (no paid plan) or none given, no line
  eq([A().placesFrom(s), A().placesFrom(free({ given_places: 5 })), A().placesFrom({ ...s, given_places: 0 }), A().placesFrom({ ...s, plan_places: null })], ['2 with Home + 3 free from Prince Solar', null, null, null]);
  eq([A().nextPayment(s), A().nextPayment({ ...s, cancel_at: '2027-01-02T10:00:00Z' }), A().nextPayment(free())], ['R49 on 2 Jan 2027', 'No payment scheduled', 'No payment scheduled']);
  eq(A().nextPayment(free({ booked: { plan: 'home', plan_name: 'Home', interval: 'year', amount_minor: 49000, from: '2027-06-02T10:00:00Z' } })), 'R490 on 2 Jun 2027');
});
test('a free tester may delete the account', () => eq(A().deleteBlocked(free()), null));

test('a first charge refused: cancelled at once, in lines that exist', () => {
  const s = free({ state: 'past_due', plan: 'home', plan_name: 'Home', free_until: null, may_delete: false, may_cancel_unpaid: true, at: '2027-06-05T10:00:00Z',
    period_end: '2027-06-03T10:00:00Z', if_cancelled_delete_at: '2027-07-05T10:00:00Z' });
  eq([A().cancelDialog(s).title, A().cancelDialog(s).steps, A().cancelDialog(s).button], ['Cancel Home?',
    [['On 5 Jun 2027', 'Nothing more is charged. Readings stop. History is kept until 5 Jul 2027, then deleted.']], 'Cancel plan']);
  eq([A().deleteBlocked(s).title, A().deleteBlocked(s).to], ['Cancel your plan first', 'cancel']);
  eq(A().deleteBlocked({ ...s, may_cancel_unpaid: false }).title, 'Pay the overdue payment first');
});

// ---- 17: removing the shared group names its plants --------------------------------------
test('remove the shared group: its claimed plants go (fix 17)', () => {
  const a = acct({ plants: [plant(7, { name: 'Gran', logins: [], claimed: true, shared: true, chosen: true }), plant(1, { chosen: true })] });
  eq(ctx.AccountText.removeLogin(a, 'share-login-id', true), ['Gran: history deleted now.']);
  eq(ctx.AccountText.removeLogin(a, 'L1'), ['Plant 1: history deleted now.']);
});

// ---- 9: the refund email names the card the payment came from ----------------------------
test('refund email: the refunded payment\'s card, not the saved one (fix 9)', () => {
  const s = { ...acct(), card: { card_type: 'visa', last4: '9999' }, time_zone: 'Africa/Johannesburg', locale: 'en-ZA', currency: 'ZAR' };
  const m = ctx.AccountText.mail({ key: 'refund', state: s, refund: { amount_minor: 4900, currency: 'ZAR', reference: 'R1', reason: 'stale',
    paid_at: '2026-12-01T08:00:00Z', paid_minor: 4900, card_type: 'mastercard', last4: '1111' } });
  const hero = m.parts.find(p => p.hero).hero;
  eq(hero.sub, 'back to Mastercard •••• 1111');
});

// ---- SOLAR-831: a hand refund after a yearly plan ended early names the plan's end ---------
test('SOLAR-831 refund email: a yearly plan ended early says so, not "your plan stays"', () => {
  const s = { ...acct(), time_zone: 'Africa/Johannesburg', locale: 'en-ZA', currency: 'ZAR' };
  const r = { amount_minor: 221250, currency: 'ZAR', reference: 'psh_y', reason: 'manual', paid_at: '2026-03-06T08:00:00Z',
              paid_minor: 295000, card_type: 'visa', last4: '4242' };
  const lead = (m) => m.parts.find(p => p.lead).lead;
  const early = ctx.AccountText.mail({ key: 'refund', state: s, refund: { ...r, ended_early: { plan_name: 'Home', interval: 'year', ended_at: '2026-12-06T10:00:00Z' } } });
  eq(lead(early), 'Your Home yearly plan ended on 6 Dec 2026. We refunded the unused months, less one month.');
  eq(early.parts.find(p => p.hero).hero.value, ctx.AccountText.mail({ key: 'refund', state: s, refund: r }).parts.find(p => p.hero).hero.value);
  // a hand refund with the plan still running keeps its line
  eq(lead(ctx.AccountText.mail({ key: 'refund', state: s, refund: { ...r, ended_early: null } })), 'We refunded part of your payment. Your plan stays as it is.');
  // the sender's own refunds keep theirs, even on an early-ended plan's payment
  eq(lead(ctx.AccountText.mail({ key: 'refund', state: s, refund: { ...r, reason: 'stale', ended_early: { plan_name: 'Home', interval: 'year', ended_at: '2026-12-06T10:00:00Z' } } })),
     'Your plan changed while you paid, so we sent it back.');
  // the plan-ended email: its title names the end, so only the refund, before "Readings have stopped.", once it is recorded
  const s2 = { ...s, state: 'ended', plan_name: null, last_plan_name: 'Home', history_kept_until: null, plants: [] };
  const ended = { ended_at: '2026-12-06T10:00:00Z', reason: 'ended_early', paid_unknown: false, owed_minor: 0 };
  eq(lead(ctx.AccountText.mail({ key: 'plan_ended', state: s2, ended: { ...ended, early_refund: { plan_name: 'Home', interval: 'year' } } })),
     'We refunded the unused months, less one month. Readings have stopped.');
  eq(lead(ctx.AccountText.mail({ key: 'plan_ended', state: s2, ended: { ...ended, early_refund: null } })), 'Readings have stopped.');
});

// ---- final review fixes -------------------------------------------------------------------
const tz = { time_zone: 'Africa/Johannesburg', locale: 'en-ZA', currency: 'ZAR' };
test('checkout confirm: nothing changes until the payment goes through (final fix 8)', () => {
  const a = acct({ ...tz, plants: [plant(1, { chosen: true }), plant(2)] });
  eq(ctx.AccountText.switchConfirm(a, [1], [2], true).lines,
    ['When the payment goes through:', 'Plant 1 stops and its history is deleted.', 'Plant 2 starts.', 'Switching often slows history loading.']);
  eq(ctx.AccountText.switchConfirm(a, [1], [], false).lines, ['All of its history is deleted now. This can\'t be undone.']);
});
test('delete reminder, plants on different dates: never one date for all (final fix 10)', () => {
  const s = { ...acct(), ...tz, at: '2026-12-10T08:00:00Z', access_ended_at: '2026-12-01T08:00:00Z', history_kept_until: '2026-12-31T08:00:00Z',
    plants: [plant(1, { chosen: true, delete_at: '2026-12-31T08:00:00Z' }), plant(2, { chosen: true, delete_at: '2027-01-20T08:00:00Z' })] };
  const m = ctx.AccountText.mail({ key: 'history_delete_soon', state: s });
  eq(m.subject, 'History of Plant 1 will be deleted on 31 Dec 2026');
  eq(m.parts[0].lead, 'Readings stopped on 1 Dec 2026. Plant 2: history kept until 20 Jan 2027. A plan before 31 Dec 2026 keeps it all.');
  const one = ctx.AccountText.mail({ key: 'history_delete_soon', state: { ...s, plants: [s.plants[0]] } });
  eq(one.subject, 'Your history will be deleted on 31 Dec 2026');
});
test('delete account: each reason its own words, no link to a section not shown (final fix 15)', () => {
  const d = (o) => ctx.AccountText.deleteBlocked({ ...acct(), ...tz, may_delete: false, owed_minor: 0, dispute_open: false, plan_name: 'Home', cancel_at: null, ...o });
  eq(d({ may_delete: true }), null);
  eq([d({ charge_open: true }).title, d({ charge_open: true }).to], ['A payment is going through', null]);
  eq(ctx.AccountText.refused('that price has ended: choose your plan again'), 'That price has ended. Choose your plan again.');
  eq([d({ dispute_open: true }).title, d({ dispute_open: true }).to], ['A payment is in dispute', null]);
  eq(d({ state: 'past_due' }).to, 'billing');
  eq([d({ state: 'ended', plan_name: null, owed_minor: 4900 }).title, d({ state: 'ended', plan_name: null, owed_minor: 4900 }).to], ['You owe R49', 'billing']);
  eq(d({}).to, 'cancel');
  eq(/null/.test(d({ plan_name: null }).text), false);
});
test('a running plan with no saved card: Add card (final fix 16)', () => {
  eq(ctx.cardAction(acct({ card: null })), 'Add card');
  eq(ctx.cardAction(acct({ card: { last4: '4242' } })), 'Change card');
  eq(ctx.cardAction(acct({ state: 'ended', plan: null, card: null })), null);
});
test('signed in: the account read again on every ps-account (final fix 14)', async () => {
  // fresh modules, with hooks that run: useEffect at once, setState recorded
  const on = {}, sets = [];
  browser({ addEventListener: (k, f) => (on[k] ??= []).push(f) });
  globalThis.reactStub = { useState: (v) => [v, (x) => sets.push(x)], useEffect: (f) => { f(); } };
  const c = await loadApp({ fresh: true });
  c.SignedIn();
  const ended = { state: 'ended' };
  accountAnswer = () => ended;
  await c.reloadAccount();
  (on['ps-account'] || []).forEach(f => f());
  delete globalThis.reactStub;
  eq(sets.includes(ended), true);
});

// ---- verify review fixes -------------------------------------------------------------------
test('pay with another card while past due: the card page, never the saved card (verify fix 2)', async () => {
  const sent = [];
  browser({ AbortSignal, fetch: async (url, o) => { sent.push(JSON.parse(o.body)); return { ok: true, json: async () => ({ status: 'pending' }) }; } });
  const was = globalThis.sbStub;
  globalThis.sbStub = { ...was, auth: { getSession: async () => ({ data: { session: { access_token: 't' } } }) } };
  const c = await loadApp({ fresh: true });
  await c.settlePayment();
  globalThis.sbStub = was;
  eq(sent, [{ settle: true, newCard: true }]);
});
test('pay screen: each plant with its own date, a date passed left out (verify fix 14)', () => {
  const s = { ...acct(), ...tz, state: 'ended', plan: null, had_plan: true, last_plan_name: 'Home', at: '2026-12-10T08:00:00Z',
    access_ended_at: '2026-12-01T08:00:00Z', history_kept_until: '2026-12-31T08:00:00Z', history_purged: false,
    plants: [plant(1, { chosen: true, delete_at: '2026-12-31T08:00:00Z' }), plant(2, { chosen: true, delete_at: '2027-01-20T08:00:00Z' }),
      plant(3, { chosen: true, delete_at: '2026-12-09T08:00:00Z' })] };
  eq(ctx.AccountText.payScreen(s).body,
    'Readings have stopped. Plant 1: history kept until 31 Dec 2026. Plant 2: history kept until 20 Jan 2027.');
  // the date covers only Plant 1 (Plant 3's has passed): named (verify 4 fix 6)
  eq(ctx.AccountText.payScreen({ ...s, plants: [s.plants[0], s.plants[2]] }).body, 'Readings have stopped. Plant 1: history kept until 31 Dec 2026.');
  const m = ctx.AccountText.mail({ key: 'history_delete_soon', state: { ...s, history_kept_until: '2027-01-20T08:00:00Z', plants: [s.plants[2], s.plants[1]] } });
  eq(m.subject, 'History of Plant 2 will be deleted on 20 Jan 2027');
});

test('remove the shared group: a plant whose share was removed is named too (verify 2 fix 4)', () => {
  const a = acct({ plants: [plant(7, { name: 'Gran', logins: [], claimed: false, shared: true, chosen: true }), plant(1, { chosen: true })] });
  eq(ctx.AccountText.removeLogin(a, 'share-login-id', true), ['Gran: history deleted now.']);
});
test('remove the shared group: a plant that did not come through the share is not named (verify 3 fix 9)', () => {
  const a = acct({ plants: [plant(7, { name: 'Gran', logins: [], claimed: true, shared: true, chosen: true }),
    plant(8, { name: 'Other', logins: [], shared: false, chosen: true })] });
  eq(ctx.AccountText.removeLogin(a, 'share-login-id', true), ['Gran: history deleted now.']);
});
test('one delete date for only some plants names them (verify 3 fix 7)', () => {
  const s = { ...acct(), ...tz, state: 'ended', plan: null, had_plan: true, last_plan_name: 'Home', at: '2026-12-10T08:00:00Z',
    access_ended_at: '2026-12-01T08:00:00Z', history_kept_until: '2026-12-31T08:00:00Z', history_purged: false,
    plants: [plant(1, { chosen: true, delete_at: '2026-12-31T08:00:00Z' }), plant(2, { chosen: true, kept_elsewhere: true, delete_at: null })] };
  eq(ctx.AccountText.payScreen(s).body, 'Readings have stopped. Plant 1: history kept until 31 Dec 2026.');
  eq(ctx.AccountText.mail({ key: 'trial_ended', state: s }).parts[0].lead.includes('Plant 1: history kept until 31 Dec 2026.'), true);
  const m = ctx.AccountText.mail({ key: 'history_delete_soon', state: s });
  eq([m.subject, m.parts[0].lead], ['History of Plant 1 will be deleted on 31 Dec 2026',
    'Readings stopped on 1 Dec 2026. A plan before 31 Dec 2026 keeps it.']);
});
test('remove: a plant gone from two logins goes with either one (verify 4 fix 3)', () => {
  const a = acct({ logins: [{ id: 'L1', username: 'a' }, { id: 'L2', username: 'b' }],
    plants: [plant(5, { logins: [], gone_logins: ['L1', 'L2'], chosen: true }), plant(6, { logins: ['L2'], gone_logins: ['L1'], chosen: true })] });
  eq(ctx.AccountText.removeLogin(a, 'L1'), ['Plant 5: history deleted now.']);
  eq(ctx.AccountText.removeLogin(a, 'L2'), ['Plant 5 and Plant 6: history deleted now.']);
});
test('remove: a plant gone from its login, then claimed, goes with the share only (verify 4 fix 3)', () => {
  const a = acct({ plants: [plant(6, { name: 'Gran', logins: [], gone_logins: ['L1'], claimed: true, shared: true, chosen: true })] });
  eq(ctx.AccountText.removeLogin(a, 'L1'), ['No chosen plant goes with it.']);
  eq(ctx.AccountText.removeLogin(a, 'share-login-id', true), ['Gran: history deleted now.']);
  eq(ctx.acctLogins(a).map(g => g.kind), ['share']);
});
test('delete refused on a stale screen: the account is read again and its fresh reason shown (verify 4 fix 7)', async () => {
  const fresh = acct({ may_delete: false, plan_name: 'Home' });
  accountAnswer = () => fresh;
  eq(await ctx.deleteRefusal('cancel your plan first'), { blocked: true });
  accountAnswer = () => acct({ may_delete: true });
  eq(await ctx.deleteRefusal('a payment is open'), { text: 'A payment is still going through. Try again tomorrow.', cancel: false });
  accountAnswer = () => null;
  eq(readFileSync(new URL('public/tabs.jsx', root), 'utf8').includes('ps-billing'), false);
});
test('one delete date, another chosen plant already deleted: names the plant (verify 4 fix 6)', () => {
  const s = { ...acct(), ...tz, state: 'ended', plan: null, had_plan: true, last_plan_name: 'Home', at: '2026-12-10T08:00:00Z',
    access_ended_at: '2026-12-01T08:00:00Z', history_kept_until: '2026-12-31T08:00:00Z', history_purged: false,
    plants: [plant(1, { chosen: true, delete_at: '2026-12-31T08:00:00Z' }), plant(2, { chosen: true, purged: true, delete_at: null })] };
  eq(ctx.AccountText.payScreen(s).body, 'Readings have stopped. Plant 1: history kept until 31 Dec 2026.');
});
test('a delete date already passed shows no "kept until" (verify 2 fix 10)', () => {
  const s = { ...acct(), ...tz, at: '2026-12-10T08:00:00Z' };
  eq(ctx.AccountText.plantKept(s, plant(1, { chosen: true, delete_at: '2026-12-09T08:00:00Z' })), null);
  eq(ctx.AccountText.plantKept(s, plant(1, { chosen: true, delete_at: '2026-12-31T08:00:00Z' })), 'History kept until 31 Dec 2026');
});
test('a free plan ended: pay screen and Billing say so, not the free week (verify 2 fix 13)', () => {
  const s = { ...acct(), ...tz, state: 'ended', plan: null, plan_name: null, had_plan: false, grant_ended: true,
    access_ended_at: '2026-12-01T08:00:00Z', plants: [] };
  eq(ctx.AccountText.payScreen(s).title, 'Your free plant allowance has ended');
  eq(ctx.AccountText.planStatus(s), 'Free plant allowance ended on 1 Dec 2026');
});
// ---- SOLAR-775: the free week used up only asks for a plan --------------------------------
const weekOver = (o = {}) => ({ ...acct(), ...tz, state: 'ended', plan: null, plan_name: null, had_plan: false, grant_ended: false,
  currency: 'ZAR', fit_all_plan: 'home', access_ended_at: '2026-12-01T08:00:00Z', at: '2026-12-02T08:00:00Z', history_kept_until: '2026-12-31T08:00:00Z',
  history_purged: false, plants: [plant(1, { chosen: true, delete_at: '2026-12-31T08:00:00Z' }), plant(2, { chosen: true, delete_at: '2026-12-31T08:00:00Z' })], ...o });
test('week over: the pay screen asks for a plan, history date only, no plan status (SOLAR-775)', () => {
  const w = A().payScreen(weekOver());
  eq([w.title, w.body, w.button], ['Choose a plan to see your plants', 'History is kept until 31 Dec 2026.', 'See plans']);
  eq([A().planTitle(weekOver()), A().planStatus(weekOver())], ['No plan', null]);
  eq(A().payScreen(weekOver({ plants: [plant(1, { chosen: true, delete_at: '2026-12-31T08:00:00Z' })] })).title, 'Choose a plan to see your plant');
});
test('plants that had their week elsewhere: the same title, no line (SOLAR-775)', () => {
  const s = weekOver({ access_ended_at: null, history_kept_until: null, plants: [plant(1, { trial_used_elsewhere: true }), plant(2, { trial_used_elsewhere: true })] });
  const w = A().payScreen(s);
  eq([w.title, w.body, A().planStatus(s)], ['Choose a plan to see your plants', '', null]);
});
test('week over email: asks for a plan, the history date, the plan that fits (SOLAR-775)', () => {
  const m = A().mail({ key: 'trial_ended', state: weekOver() });
  eq([m.subject, m.title, m.parts[0].lead], ['Choose a plan to see your plants', 'Choose a plan to see your plants',
    'History is kept until 31 Dec 2026. For your plants: Home, R49 a month.']);
  const one = A().mail({ key: 'trial_ended', state: weekOver({ plants: [weekOver().plants[0]] }) });
  eq(one.subject, 'Choose a plan to see your plant');
  if (!/For your plant: Home/.test(one.parts[0].lead)) throw new Error(one.parts[0].lead);
});
test('the week ends soon: choose a plan to keep your readings, notice and email (SOLAR-775)', () => {
  const s = weekOver({ state: 'trialing', access_ended_at: null, trial_ends_at: '2026-12-04T08:00:00Z', trial_ends_soon: true, places: 5 });
  const n = A().notices(s)[0], m = A().mail({ key: 'trial_ends_soon', state: s });
  eq([n.kind, n.title.startsWith('Your free week ends Fri'), n.body, n.bodyShort], ['trial_ends_soon', true, 'Choose a plan to keep your readings. For your plants: Home, R49 a month.', null]); // the phone card says it all too
  eq([m.subject, m.parts[0].lead], [n.title, n.body]);
});
test('a plant that had its week elsewhere: Plan needed, label, pick and refusal (SOLAR-775)', () => {
  // week_used_elsewhere is the server's (screen_state, SOLAR-820): true before and in the week
  eq(['none', 'trialing', 'active'].map(state => A().plantTag(weekOver({ state }), plant(1, { trial_used_elsewhere: true, week_used_elsewhere: state !== 'active' }))),
    ['Plan needed', 'Plan needed', 'Not on your plan']);
  eq(A().plantTag(weekOver({ state: 'trialing' }), plant(1, { trial_used_elsewhere: true, week_used_elsewhere: false })), 'Not on your plan'); // the server's word, not the state's
  eq(A().choosePlants(weekOver({ state: 'trialing', trial_places: 5 })).usedElsewhere, 'Plan needed');
  eq(A().refused('plant 1 already had its free week'), 'A plant you ticked needs a plan. Untick it.');
  eq(readFileSync(new URL('public/tabs.jsx', root), 'utf8').includes('tag ? <span className="pm-state">{tag}</span>'), true); // Plants shows the word, no lock (SOLAR-954)
});
test('plans pop-up head: a plan asked for, never "ended" or "again" (SOLAR-953)', () => {
  eq(A().plansHead(weekOver()), { title: 'Choose a plan', sub: 'Get access to your solar readings.' });
  eq(A().plansHead(weekOver({ had_plan: true })).title, 'Plans');
});
test('the old words are in no screen or email (SOLAR-775)', () => {
  for (const f of ['supabase/functions/_shared/text.ts', 'supabase/functions/_shared/email.ts', 'public/tabs.jsx', 'public/link.jsx', 'public/app.jsx'])
    eq([f, readFileSync(new URL(f, root), 'utf8').match(/free week (has )?ended["`' ]|free week used["`']|had (its|their) free week[."`']/i)?.[0] ?? null], [f, null]);
});
test('a change on a cancelled plan is refused with Keep first (verify 2 fix 5)', () => {
  eq(ctx.AccountText.refused('the plan is cancelled'), 'Keep your plan first.');
});

test('remove login with a payment pending: history kept while it is pending (verify 5 fix 6)', () => {
  const a = acct({ plants: [plant(1, { chosen: true, payment_hold: true }), plant(2, { chosen: true })] });
  eq(ctx.AccountText.removeLogin(a, 'L1'), ['Plant 2: history deleted now.', 'Plant 1: history kept while a payment is pending.']);
});
test('delete refused while a read is on its way: waits for it, then reads again (verify 5 fix 7)', async () => {
  const stale = acct({ may_delete: true }), fresh = acct({ may_delete: false, plan_name: 'Home' });
  // a read on its way that lands the stale state, then the fresh one
  accountAnswer = () => new Promise((r) => setTimeout(() => r(stale), 5));
  const onItsWay = ctx.reloadAccount();
  accountAnswer = () => fresh;
  eq(await ctx.deleteRefusal('cancel your plan first'), { blocked: true });
  eq(await onItsWay, stale);
  accountAnswer = () => null;
});
test('an interval switch booked with a plan change names the next plan (verify 5 fix 8)', () => {
  const s = { ...acct(), ...tz, plan_name: 'Family', next_plan_name: 'Home', next_interval: 'year', period_end: '2026-12-31T08:00:00Z',
    next_amount_minor: 49000 };
  eq(ctx.AccountText.mail({ key: 'change_booked', state: s, event: { kind: 'interval', before: null, after: null } }).subject,
    'Home is paid yearly from 31 Dec 2026');
});

// ---- SOLAR-644: an unpaid renewal says what happened and what to do ----------------------
const T = () => ctx.AccountText;
const unpaid = (o = {}) => ({ ...acct(), time_zone: 'Africa/Johannesburg', locale: 'en-ZA', currency: 'ZAR', state: 'past_due', plan: 'family',
  plan_name: 'Family', amount_due_minor: 9900, plan_ends_at: '2026-12-08T21:59:59.999Z', at: '2026-11-24T08:00:00Z',
  due_bill: { id: '11111111-2222-3333-4444-555555555555', plan: 'family', plan_name: 'Family', interval: 'month', amount_minor: 9900, currency: 'ZAR' }, ...o });
test('Billing note: each reason its own words, the plan named once (SOLAR-644 §2, council)', () => {
  const end = 'Pay by 8 Dec 2026 to keep your readings.';
  eq(T().pastDueNote(unpaid({ past_due_reason: 'refused' })).text, `Your R99 payment didn't go through. We won't try your saved card again. ${end}`);
  eq(T().pastDueNote(unpaid({ past_due_reason: 'no_card' })).text, `Your R99 payment is due. ${end}`);
  eq(T().pastDueNote(unpaid({ past_due_reason: 'retrying', next_try_on: '2026-11-27' })).text,
    `Your R99 payment didn't go through. We'll try your card again on 27 Nov 2026. ${end}`);
  eq(T().pastDueNote(unpaid({ past_due_reason: 'last_try_failed' })).text, `Your R99 payment didn't go through. We won't try your card again. ${end}`);
  eq(T().pastDueNote(unpaid({ past_due_reason: 'checking' })), { text: "We're still checking your R99 payment. You don't need to do anything.", button: null });
  eq(T().pastDueNote(unpaid()).text, `Your R99 payment is overdue. ${end}`);
  eq(T().pastDueNote(unpaid({ card: { card_type: 'visa', last4: '4081' } })).button, 'Pay with another card');
  // no card saved: nothing to call "another" (SOLAR-825)
  eq(T().pastDueNote(unpaid({ past_due_reason: 'no_card', card: null })).button, 'Pay');
});
test('a booked downgrade: the smaller plan is paid, the running plan ends (SOLAR-644 §1e)', () => {
  const s = unpaid({ past_due_reason: 'no_card', due_bill: { id: 'x', plan: 'home', plan_name: 'Home', interval: 'month', amount_minor: 4900, currency: 'ZAR' } });
  eq(T().pastDueNote(s).text, 'Your R49 payment for Home is due. Pay by 8 Dec 2026 to keep your readings.');
  eq(T().notices(s)[0].title, 'Home payment due');
  eq(T().notices(s)[0].body, 'Pay R49 by 8 Dec 2026 to keep your readings.');
  eq(T().pastDueNote({ ...s, past_due_reason: 'checking' }).text, "We're still checking your R49 payment for Home. You don't need to do anything.");
});
test('delete account while the bank answers: nothing to pay, try again after (council)', () => {
  eq(T().deleteBlocked(unpaid({ past_due_reason: 'checking' })), { title: "We're checking a payment", text: 'You can delete your account once the check is done.', action: null, to: null });
  eq(T().deleteBlocked(unpaid({ past_due_reason: 'refused' })).title, 'Pay the overdue payment first');
});
test('Live card and bell: built from state, none while the bank answers (SOLAR-644 §5)', () => {
  const n = T().notices(unpaid({ past_due_reason: 'retrying', next_try_on: '2026-11-27', card: { card_type: 'visa', last4: '4081' }, interval: 'year', amount_due_minor: 199000,
    due_bill: { id: 'x', plan: 'family', plan_name: 'Family', interval: 'year', amount_minor: 199000, currency: 'ZAR' } }))[0];
  eq([n.title, n.body, n.button], ['Family payment failed', `Pay ${T().money(199000, 'ZAR')} by 8 Dec 2026 to keep your readings.`, 'Pay with another card']);
  eq(T().notices(unpaid({ past_due_reason: 'no_card', card: null }))[0].button, 'Pay'); // SOLAR-825
  eq(T().notices(unpaid({ past_due_reason: 'refused', card: null, refused_card: { card_type: 'visa', last4: '4081' } }))[0].button, 'Pay'); // a refused card is not saved (SOLAR-825)
  eq(T().notices(unpaid({ past_due_reason: 'checking' })).length, 0);
  eq(T().notices(unpaid())[0].title, 'Family payment overdue');
});
test('account menu: payment, login, both; nothing while the bank answers (SOLAR-644 §5)', () => {
  eq(T().accountAlert(unpaid({ past_due_reason: 'refused' }), false), 'Payment failed');
  eq(T().accountAlert(unpaid({ past_due_reason: 'no_card' }), false), 'Payment due');
  eq(T().accountAlert(unpaid({ past_due_reason: 'retrying' }), true), 'Needs attention');
  eq(T().accountAlert(unpaid({ past_due_reason: 'checking' }), true), 'Reconnect a login');
  eq(T().accountAlert(unpaid({ past_due_reason: 'checking' }), false), null);
  eq(T().accountAlert(unpaid(), false), 'Payment due');
});
test('past the pay-by date while a payment is checked: the plan runs on, checking (SOLAR-644, council D)', () => {
  const s = unpaid({ past_due_reason: 'checking', renewal_in_flight: true, held_reference: 'psh_x', at: '2026-12-09T02:00:00Z' });
  eq(T().planTitle(s), 'Family');
  eq(T().planStatus(s), "We're still checking your R99 payment. You don't need to do anything.");
  eq(T().notices(s).length, 0);
});
test('a card refused for good: shown, marked, never offered to charge (SOLAR-644, council G)', () => {
  const s = unpaid({ past_due_reason: 'refused', card: null, refused_card: { last4: '4081', exp_month: 12, exp_year: 2030, card_type: 'visa' } });
  eq([T().cardLine(s, s.refused_card), T().cardSub(s)], ['Visa •••• 4081', "Can't be charged"]);
  eq(T().cardLine(s), null);
  eq(T().cardSub({ ...s, refused_card: null }), null);
});
test('emails: soft, refused, no card; the pay-by line under the title; the button names the bill (SOLAR-644 §1, council)', () => {
  const bill = { kind: 'renewal', plan: 'family', plan_name: 'Family', interval: 'month', amount_minor: 9900, currency: 'ZAR', card_type: 'visa', last4: '4081' };
  const soft = T().mail({ key: 'payment_failed', state: unpaid({ past_due_reason: 'retrying', next_try_on: '2026-11-27', card: { card_type: 'visa', last4: '4081' } }), bill });
  eq([soft.subject, soft.title, soft.sub, soft.parts[0].lead], ["Your Family payment didn't go through", 'Pay R99 by 8 Dec 2026 to keep your readings', undefined,
    "We couldn't charge your Visa •••• 4081."]);
  eq(soft.parts[1].rows, [['Next try', '27 Nov 2026']]);
  eq(soft.parts[2].button, { label: 'Pay with another card', page: 'pay', bill: '11111111-2222-3333-4444-555555555555' });
  eq(soft.parts[3].note, 'Or open Billing in the app.');
  eq(T().mail({ key: 'card_update', state: unpaid({ past_due_reason: 'refused', card: null, refused_card: { card_type: 'visa', last4: '4081' } }), bill }).parts[1].button.label, 'Pay'); // SOLAR-825
  eq(T().mail({ key: 'payment_failed', state: unpaid({ past_due_reason: 'last_try_failed' }), bill: { ...bill, last4: null } }).parts[0].lead,
    "We couldn't charge your saved card. We won't try again.");
  const hard = T().mail({ key: 'card_update', state: unpaid({ past_due_reason: 'refused' }), bill });
  eq([hard.sub, hard.parts[0].lead], [undefined, "We couldn't charge your Visa •••• 4081. We won't try this card again."]);
  const none = T().mail({ key: 'payment_due', state: unpaid({ past_due_reason: 'no_card' }), bill });
  eq([none.subject, none.title, none.sub, none.parts[0].lead], ['Your Family payment is due', 'Pay R99 by 8 Dec 2026 to keep your readings', undefined, "There's no card saved, so nothing was charged."]);
  eq(none.parts[1].button.label, 'Pay'); // no card saved: nothing to call "another" (SOLAR-825)
  const down = T().mail({ key: 'payment_due', state: unpaid(), bill: { ...bill, plan_name: 'Home', amount_minor: 4900 } });
  eq([down.subject, down.title], ['Your Home payment is due', 'Pay R49 for Home by 8 Dec 2026 to keep your readings']);
});
test('LG7 money taken back (SOLAR-683 g): its own line, receipt and emails, never a plan; paid from Billing', () => {
  const owed = { kind: 'owed', plan: 'family', plan_name: 'Family', interval: 'month', amount_minor: 9900, currency: 'ZAR', card_type: 'visa', last4: '4081',
    period_start: null, period_end: null, paid_at: '2026-12-05T08:00:00Z', taken_at: '2026-12-02T08:00:00Z', refunded_minor: 0 };
  eq(T().billRow({ ...acct(), ...tz }, owed).what, 'Money taken back, 2 Dec 2026');
  const rc = T().mail({ key: 'receipt', state: unpaid(), bill: owed });
  eq(rc.parts[0].rows, [['For', 'Money your bank took back'], ['Card', 'Visa •••• 4081']]);
  const due = T().mail({ key: 'payment_due', state: unpaid({ past_due_reason: 'no_card' }), bill: owed });
  eq([due.subject, due.title, due.parts[0].lead], ['Your R99 payment is due', 'Pay R99 by 8 Dec 2026 to keep your readings',
    "Your bank took back R99 you paid us in a dispute. There's no card saved, so nothing was charged."]);
  eq(T().mail({ key: 'payment_failed', state: unpaid({ past_due_reason: 'retrying', next_try_on: '2026-11-27' }), bill: owed }).subject, "Your R99 payment didn't go through");
  const back = { id: 'b1', kind: 'owed', plan: 'family', plan_name: 'Family', interval: 'month', amount_minor: 9900, currency: 'ZAR' };
  eq(T().pastDueNote(unpaid({ past_due_reason: 'no_card', due_bill: back })).text, 'Your bank took back R99 you paid us in a dispute. Pay by 8 Dec 2026 to keep your readings.');
  const ended = { ...acct(), ...tz, state: 'ended', owed_minor: 9900, due_bill: back };
  eq(T().owedNote(ended), { text: 'Your bank took back R99 in a dispute. Pay it before you choose a plan.', button: 'Pay' });
  eq([T().payScreen(ended).title, T().payScreen(ended).body, T().payScreen(ended).action], ['Payment due', 'Your bank took back R99 in a dispute. Pay it before you choose a plan.', 'pay']);
  eq(T().owedNote({ ...ended, owed_minor: 0, due_bill: null }), null);
  eq(T().refused('money is owed: pay it first'), 'Pay the overdue payment first.');
  const back2 = T().mail({ key: 'refund', state: unpaid(), refund: { amount_minor: 9900, paid_minor: 9900, currency: 'ZAR', reference: 'psh_x', reason: 'owed_first', paid_at: '2026-12-02T08:00:00Z' } });
  eq(back2.parts[0].lead, "The money your bank took back is paid first, so we sent this back. We'll charge it again after that.");
  const wall = T().payScreen({ ...ended, had_plan: true, last_plan_name: 'Family', access_ended_at: '2026-12-01T08:00:00Z', plants: [] });
  eq([wall.button, wall.action], ['Pay', 'pay']);
  // Billing shows the owed note in its own box: the card body says it once, not twice (SOLAR-824)
  const owedEnded = { ...ended, had_plan: true, last_plan_name: 'Family', access_ended_at: '2026-12-01T08:00:00Z', history_kept_until: '2026-12-31T08:00:00Z' };
  eq(/took back/.test(T().payScreen(owedEnded).body), true);
  eq(/took back/.test(T().payScreen(owedEnded, true).body), false);
  eq(T().payScreen(owedEnded, true).body.startsWith('Readings have stopped.'), true);
  eq(T().notices(ended).map((n) => [n.kind, n.action]), [['owed', 'pay']]);
  eq(T().accountAlert(ended, false), 'Payment due');
  eq(T().notices(unpaid({ past_due_reason: 'no_card', due_bill: back }))[0].title, 'Payment due');
  const loose = T().mail({ key: 'payment_due', state: { ...ended, plan_ends_at: null }, bill: owed });
  eq([loose.subject, loose.title, loose.parts[0].lead], ['Your R99 payment is due', 'Pay R99', 'Your bank took back R99 you paid us in a dispute. Pay it to start a plan again.']);
  eq(T().mail({ key: 'payment_due', state: { ...ended, plan_ends_at: null }, bill: { ...owed, id: 'b2' } }).parts[1].button.bill, 'b2');
});
test('SOLAR-718 a refunded payment stays listed; a part refund says how much came back (B18, SOLAR-489)', () => {
  const b = { kind: 'renewal', plan: 'home', plan_name: 'Home', interval: 'month', amount_minor: 4900, currency: 'ZAR', paid_at: '2026-12-05T08:00:00Z', period_start: null, period_end: null };
  eq(T().billRow({ ...acct(), ...tz }, { ...b, refunded_minor: 4900 }).note, 'Refunded');
  eq(T().billRow({ ...acct(), ...tz }, { ...b, refunded_minor: 2000 }).note, 'R20 refunded');
  eq(T().billRow({ ...acct(), ...tz }, { ...b, refunded_minor: 0 }).note, null);
});
test('reminder 3 days before an unpaid plan ends: title and button only (SOLAR-654)', () => {
  const bill = { kind: 'renewal', plan: 'family', plan_name: 'Family', interval: 'month', amount_minor: 9900, currency: 'ZAR', card_type: 'visa', last4: '4081' };
  const r = T().mail({ key: 'payment_reminder', state: unpaid({ past_due_reason: 'last_try_failed', card: { card_type: 'visa', last4: '4081' } }), bill });
  eq([r.subject, r.title, r.sub], ['Your Family payment is still due', 'Pay R99 by 8 Dec 2026 to keep your readings', undefined]);
  eq(r.parts.map((p) => Object.keys(p)[0]), ['button', 'note']);
  eq(r.parts[0].button, { label: 'Pay with another card', page: 'pay', bill: '11111111-2222-3333-4444-555555555555' });
  const down = T().mail({ key: 'payment_reminder', state: unpaid({ past_due_reason: 'no_card' }), bill: { ...bill, plan_name: 'Home', amount_minor: 4900 } });
  eq([down.subject, down.title], ['Your Home payment is still due', 'Pay R49 for Home by 8 Dec 2026 to keep your readings']);
});
test('plan ended: unpaid says so, unless a payment is still unanswered (SOLAR-644 §1d)', () => {
  const s = unpaid({ state: 'ended', plan_name: null, last_plan_name: 'Family', history_kept_until: null, plants: [] });
  const m = (ended) => T().mail({ key: 'plan_ended', state: s, ended });
  eq([m({ ended_at: '2026-12-08T21:59:59.999Z', reason: 'unpaid', paid_unknown: false }).title,
    m({ ended_at: '2026-12-08T21:59:59.999Z', reason: 'unpaid', paid_unknown: false }).parts[0].lead],
    ['Family ended on 8 Dec 2026', "We didn't receive the renewal payment, so readings have stopped."]);
  eq(m({ ended_at: '2026-12-08T21:59:59.999Z', reason: 'unpaid', paid_unknown: true }).parts[0].lead, 'Readings have stopped.');
  eq(m({ ended_at: '2026-12-08T21:59:59.999Z', reason: 'cancelled', paid_unknown: false }).parts[0].lead, 'Readings have stopped.');
});
test('SOLAR-720 plan ended over money taken back: the dispute, the amount still owed, a Pay button', () => {
  const back = { id: 'b1', kind: 'owed', plan: 'family', plan_name: 'Family', interval: 'month', amount_minor: 9900, currency: 'ZAR' };
  const s = unpaid({ state: 'ended', plan_name: null, plan_ends_at: null, last_plan_name: 'Family', history_kept_until: null, plants: [], owed_minor: 9900, due_bill: back });
  const ended = { ended_at: '2026-12-08T21:59:59.999Z', reason: 'unpaid', paid_unknown: false, owed_minor: 9900 };
  const e = T().mail({ key: 'plan_ended', state: s, ended });
  eq([e.subject, e.title, e.parts[0].lead], ['Your Family plan has ended', 'Family ended on 8 Dec 2026',
    "Your bank took back R99 you paid us in a dispute. It's still owed, so readings have stopped."]);
  eq(e.parts.slice(1), [{ button: { label: 'Pay', page: 'pay', bill: 'b1' } }, { note: 'Or open Billing in the app.' }]);
  // paid between the end and the email: still why it ended, nothing to pay
  const late = T().mail({ key: 'plan_ended', state: { ...s, owed_minor: 0, due_bill: null }, ended });
  eq([late.parts[0].lead, late.parts[1].button.page], ["Your bank took back R99 you paid us in a dispute. It wasn't paid in time, so readings have stopped.", 'plans']);
  // a renewal left unpaid with nothing owed keeps its own line
  const r = T().mail({ key: 'plan_ended', state: { ...s, owed_minor: 0, due_bill: null }, ended: { ...ended, owed_minor: 0 } });
  eq([r.parts[0].lead, r.parts[1].button.page], ["We didn't receive the renewal payment, so readings have stopped.", 'plans']);
});
test('pay flow words: refusals, paid, closed (SOLAR-644 §6)', () => {
  eq(T().refused('a payment is already in progress'), 'A payment is already in progress.');
  eq(T().refused('this payment has already been made'), 'This payment has already been made.');
  eq(T().refused('this payment is no longer due'), 'This payment is no longer due.');
  eq(T().refused('pay the failed payment first'), 'Pay the overdue payment first.');
  eq(T().paidText({ kind: 'renewal', plan_name: 'Family', changed: false }), 'Payment received. Family carries on.');
  eq(T().paidText({ kind: 'renewal', plan_name: 'Home', changed: true }), 'Payment received. Home is now your plan.');
  eq(T().paidText({ kind: 'purchase', plan_name: 'Home' }), 'Payment received.');
  eq(T().pay.cardNotSaved, "We couldn't save this card. The card check will be refunded. Try another card.");
  eq(T().pay.void, 'Payment not completed.');
});

// SOLAR-820: the pick's places and which plants may start are the server's, whatever the state says
test('the pick reads choose_places and may_start as sent (SOLAR-820)', () => {
  eq([A().pickCount(1, 3).count, A().pickCount(1, 3).word, A().pickCount(1, 1).word], ['1 of 3', 'plants chosen', 'plant chosen']);
  eq(ctx.mayPick(acct({ places: 2, open: 2, free_places: 2, plants: [plant(1, { may_start: false })] }), true), false);
  eq(ctx.linkPick(acct({ state: 'trialing', trial_places: 5, free_places: 5, plants: [plant(1, { trial_used_elsewhere: true, may_start: true })] }), [1]), { on: [1], pick: [] });
});

// SOLAR-823: in the choose pick a "Plan needed" plant is shut and never ticked from a prefill;
// in the checkout pick (a plan) it can be
test('a Plan needed plant can\'t be ticked in the choose pick (SOLAR-823)', () => {
  const a = acct({ state: 'trialing', trial_places: 5, places: 0, free_places: 5,
    plants: [plant(1), plant(2, { trial_used_elsewhere: true })] });
  const shut = (mode) => {
    globalThis.reactStub = { useState: (v) => [typeof v === 'function' ? v() : v, () => {}], useEffect() {}, useRef: (v) => ({ current: v }), useMemo: (f) => f(), useCallback: (f) => f };
    try {
      const find = (el, ok) => { if (Array.isArray(el)) { for (const x of el) { const r = find(x, ok); if (r) return r; } return null; } return !el?.props ? null : ok(el) ? el : find(el.props.children, ok); };
      const pick = find(ctx.ChooseDialog({ acct: a, mode, plan: { name: 'Home', places: 2 }, prefill: [1, 2], onDone() {} }), e => e.props.lock && e.props.logins);
      return [1, 2].map(id => pick.props.lock({ plant_id: id })).concat([pick.props.value]);
    } finally { delete globalThis.reactStub; }
  };
  eq(shut('choose'), [false, true, [1]]);
  eq(shut('checkout').slice(0, 2), [false, false]);
});

let failed = 0;
for (const c of cases) {
  try { await c.fn(); console.log('ok    ' + c.name); }
  catch (e) { failed++; console.log('FAIL  ' + c.name + ': ' + e.message); }
}
console.log(`${cases.length} billing screen tests, ${failed} failed`);
process.exit(failed ? 1 : 0);
