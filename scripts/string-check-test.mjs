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
eq('a string that made nothing while its sibling made 6.5 kWh alerts', run(health(0.01)), ['alert', ['nothing']]);
eq('that dead string still alerts on a day the battery was full', run(full(health(0.01))), ['alert', ['nothing']]);
eq('on a full-battery day a string at a third of usual is not called low', run(full(health(2.5))), ['unchecked', []]);
eq('a third of usual on a normal day is low', run(health(2.5)), ['alert', ['low']]);
eq('under 2 kWh today is not judged', run(health(0.01, (h) => ({ ...h, todayKwh: 1.99 }))), ['dim', []]);
eq('one string: single', run(health(7.83, (h) => ({ ...h, inverters: [h.inverters[0]] }))), ['single', []]);
eq('no strings: none', run({ todayKwh: 0, historyDays: 0, inverters: [] }), ['none', []]);
eq('a string usually under 2% is not judged', run(health(0.01, (h) => { h.inverters[0].strings[0].usualPlantShare = 0.019; return h; })), ['ok', []]);
process.exit(bad ? 1 : 0);
