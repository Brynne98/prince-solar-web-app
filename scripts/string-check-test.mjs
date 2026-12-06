#!/usr/bin/env node
// SOLAR-794: the string check is the server's (plants.string_check; was the app's panelsVerdict).
// LOCAL database only, at the newest migration (STATE_DB_URL, local-db.mjs). A pure function: the
// figures go in as api_string_health sends them, nothing is written.
//   node scripts/string-check-test.mjs     exit 1 on any failure
import { psql } from './local-db.mjs';

const health = (kwh2, edit = (h) => h) => edit({ todayKwh: 14.37, historyDays: 14, inverters: [
  { sn: 'M1', strings: [{ no: 2, todayKwh: kwh2, todayInvShare: 1, usualInvShare: 1, todayPlantShare: +(kwh2 / 14.37).toFixed(4), usualPlantShare: 0.5254 }], battFull: false },
  { sn: 'S1', strings: [{ no: 2, todayKwh: 6.54, todayInvShare: 1, usualInvShare: 1, todayPlantShare: 0.4554, usualPlantShare: 0.4746 }], battFull: false }] });
const full = (h) => { h.inverters.forEach((i) => { i.battFull = true; }); return h; };
const run = (h) => {
  const r = psql(`select plants.string_check($j$${JSON.stringify(h)}$j$::jsonb)`, ['-At']);
  if (r.status !== 0) { console.error(r.stderr); process.exit(1); }
  const o = JSON.parse(r.stdout);
  return [o.check, o.inverters.flatMap((i) => i.strings.map((s) => s.alert)).filter(Boolean)];
};
let bad = 0;
const eq = (name, got, want) => {
  const ok = JSON.stringify(got) === JSON.stringify(want);
  console.log(`${ok ? 'ok  ' : 'FAIL'}  ${name}${ok ? '' : `: got ${JSON.stringify(got)}, want ${JSON.stringify(want)}`}`);
  if (!ok) bad++;
};
eq('3 days of history is still learning, no alert', run(health(7.83, (h) => ({ ...h, historyDays: 3 }))), ['learning', []]);
eq('normal day, no alert', run(health(7.83)), ['ok', []]);
const toGo = (days) => JSON.parse(psql(`select plants.string_check($j$${JSON.stringify(health(7.83, (h) => ({ ...h, historyDays: days })))}$j$::jsonb)->'daysToGo'`, ['-At']).stdout);
eq('SOLAR-805 days to go: 3 of 7 days of history leaves 4, 14 leaves none', [toGo(3), toGo(14)], [4, 0]);
eq('a string that made nothing while its sibling made 6.5 kWh alerts', run(health(0.01)), ['alert', ['nothing']]);
eq('that dead string still alerts on a day the battery was full', run(full(health(0.01))), ['alert', ['nothing']]);
eq('on a full-battery day a string at a third of usual is not called low', run(full(health(2.5))), ['unchecked', []]);
eq('a third of usual on a normal day is low', run(health(2.5)), ['alert', ['low']]);
eq('under 2 kWh today is not judged', run(health(0.01, (h) => ({ ...h, todayKwh: 1.99 }))), ['dim', []]);
eq('one string: single', run(health(7.83, (h) => ({ ...h, inverters: [h.inverters[0]] }))), ['single', []]);
eq('no strings: none', run({ todayKwh: 0, historyDays: 0, inverters: [] }), ['none', []]);
eq('a string usually under 2% is not judged', run(health(0.01, (h) => { h.inverters[0].strings[0].usualPlantShare = 0.019; return h; })), ['ok', []]);
// SOLAR-802: "Usually X by now" is the server's: a one-string inverter's usual share of the plant's
// today; a string of a 2-string inverter its usual share of that inverter's today
const usual = (h) => JSON.parse(psql(`select plants.string_check($j$${JSON.stringify(h)}$j$::jsonb)`, ['-At']).stdout)
  .inverters.flatMap((i) => i.strings.map((s) => s.usualKwh));
eq('usual kWh by now, one string an inverter: its usual share of the plant', usual(health(2.5)), [7.549998, 6.820002]);
eq('usual kWh by now, two strings: its usual share of the inverter', usual(health(2.5, (h) => {
  h.inverters[0].strings = [{ ...h.inverters[0].strings[0], usualInvShare: 0.6 }, { no: 3, todayKwh: 5, todayInvShare: 0.67, usualInvShare: 0.4, todayPlantShare: 0.3, usualPlantShare: 0.3 }];
  return h; })), [4.5, 3, 6.820002]);
// the panels' final state (SOLAR-817): an inverter not reporting outranks the check; night turns
// dim into dull and ok into resting
const state = (h) => {
  const r = psql(`select plants.string_check($j$${JSON.stringify(h)}$j$::jsonb)->>'state'`, ['-At']);
  if (r.status !== 0) { console.error(r.stderr); process.exit(1); }
  return r.stdout.trim();
};
eq('state: ok by day is normal', state(health(7.83)), 'normal');
eq('state: ok at night is resting', state(health(7.83, (h) => ({ ...h, night: true }))), 'resting');
eq('state: dim by day is early', state(health(7.83, (h) => ({ ...h, todayKwh: 1.5 }))), 'early');
eq('state: dim at night is dull', state(health(7.83, (h) => ({ ...h, todayKwh: 1.5, night: true }))), 'dull');
eq('state: an inverter not reporting outranks an alert', state(health(2.5, (h) => ({ ...h, silent: ['S1'] }))), 'silent');
eq('state: alert stays alert at night', state(health(0.01, (h) => ({ ...h, night: true }))), 'alert');
eq('state: no strings is none, even with one not reporting', state({ todayKwh: 0, historyDays: 0, inverters: [], silent: ['M1'] }), 'none');
process.exit(bad ? 1 : 0);
