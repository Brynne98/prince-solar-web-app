// Warning tests (SOLAR-231): does each warning the app shows fire on a real problem and stay
// quiet on real normal data? Runs the app's modules (scripts/app-modules.mjs)
// against api_overview answers recorded from production, changed one fact at a time.
//   node scripts/warning-tests.mjs        exit 1 on any failure
// A case marked `gap` is a known wrong answer, kept so the fix can be proven: its body
// returns whether the answer is right; false prints GAP and does not fail the run, true
// prints FIXED (drop its mark then). A gap case that throws is a failure like any other.
import { readFileSync } from 'node:fs';
import { browser, loadApp, closeApp } from './app-modules.mjs';

const root = new URL('..', import.meta.url);
const fixture = name => JSON.parse(readFileSync(new URL('scripts/fixtures/warnings/' + name + '.json', root), 'utf8'));

// The app's modules with a stub browser and a stub Supabase client whose api_overview answer
// each case sets.
browser();
let answer = null;
globalThis.sbStub = { rpc: async () => ({ data: answer, error: null }) };
const ctx = await loadApp();

// The plant's answer as the server stores it (plants.now, SOLAR-705), for a recorded overview
// that came before it: every inverter on time, the grid and battery as the recording read them.
// A case changes it as it changes the rest.
function stateOf(api) {
  const t = api.totals || {}, gp = t.gridPresent;
  return {
    status: 'live', reason: null, login: 'ok', lastTs: api.lastTs, total: api.inverters.length, late: 0, notReporting: 0,
    inverters: Object.fromEntries(api.inverters.map(i => [i.sn, { state: 'on_time', readAt: i.readAt,
      batt: i.battery.signedPower == null ? 'unknown' : i.battery.signedPower > 0 ? 'charging' : i.battery.signedPower < 0 ? 'discharging' : 'idle' }])),
    grid: (() => { const kind = (api.config || {}).hasGrid === false ? 'off_grid' : gp === false ? 'outage' : 'grid';
      return { now: gp === true ? 'on' : gp === false ? 'off' : 'unknown', kind, gridOff: kind === 'outage', usesGrid: kind !== 'off_grid' }; })(),
    battery: { dir: t.batteryDirection || 'unknown', toEmpty: null, toFull: null },
    hasBattery: (api.config || {}).hasBattery ?? null,
    figures: { today: { pv: t.todayPv, load: null, imp: t.todayGridImport, exp: t.todayGridExport } },
  };
}
// One recorded answer, changed by `edit`, through the page's own snapshot code.
async function snap(name, edit = () => {}) {
  const api = fixture(name);
  api.state = stateOf(api);
  edit(api, Object.fromEntries(api.inverters.map(i => [i.sn, i])), api.state);
  // the live sample (SOLAR-716) as the recording's totals read, after the case's change
  const t = api.totals || {};
  api.state.live ??= { pv: t.pv, load: t.load, grid: t.grid, batt: t.batteryPower, soc: t.soc };
  answer = api;
  // Equipment lays the inverter list (api_inverters) over the snapshot, with its battery figures.
  // The hottest pack read now is the server's (SOLAR-802, scripts/sql/equipment-tests.sql); here it
  // stands in for what the server answers for this recording, after the case's change
  const tc = i => i.battery.temperature;
  const top = api.inverters.filter(i => (api.state.inverters[i.sn] || {}).state !== 'not_reporting' && i.battery.soc != null && tc(i) != null)
    .sort((x, y) => tc(y) - tc(x))[0];
  const live = api.inverters.filter(i => (api.state.inverters[i.sn] || {}).state !== 'not_reporting' && ((i.battery.numberOfBatteries ?? 1) > 0 || i.battery.soc > 0));
  const read = live.filter(i => i.battery.soc != null);
  const sensorOff = read.length > 0 && ((api.config || {}).batteryBanks === 'shared'
    ? read.length === live.length && !read.some(i => tc(i) != null) : read.some(i => tc(i) == null));
  const battery = { temp: top ? tc(top) : null, tempWord: top ? top.battery.tempWord ?? null : null, sensorOff };
  // each inverter's name and place are the server's too (private.inv_list, scripts/inv-name-test.mjs): main first
  // when every model is a role (SOLAR-938), else the list's order; the owner's name, else Inverter k
  const roles = api.inverters.every(i => /^(M1|S[2-4])$/.test(i.model || ''));
  (roles ? [...api.inverters].sort((x, y) => x.model[1] - y.model[1]) : api.inverters)
    .forEach((i, k) => { i.k ??= k + 1; i.name ??= i.alias && i.alias !== i.sn ? i.alias : 'Inverter ' + (k + 1); });
  return ctx.withInverters(await ctx.fetchSnapshot(), { inverters: api.inverters, battery });
}
const at = s => new Date(s.updated).getTime(); // judge as of the recorded answer
const issues = st => st.issues.map(i => i.title);

const cases = [];
const test = (name, fn, opts = {}) => cases.push({ name, fn, ...opts });
const eq = (got, want) => { if (JSON.stringify(got) !== JSON.stringify(want)) throw new Error('got ' + JSON.stringify(got) + ', want ' + JSON.stringify(want)); };
// an inverter the server calls not reporting, and the count the header adds (plants.now_build's detail)
const quiet = (st, sn) => { st.inverters[sn].state = 'not_reporting'; st.notReporting += 1; st.detail = { notReporting: st.notReporting, total: st.total }; };

// ---- Inverter online or offline: the server's word (R1), shown as it is ------------------
test('an inverter the server has on time is online, whatever SunSynk\'s flag', async () => {
  const s = await snap('overview-three-shared-offgrid');
  eq(s.inverters.find(i => i.sn === 'S1').status, 'online');
});
test('late is still online on screen, marked late', async () => {
  const s = await snap('overview-two-shared-grid', (a, i, st) => { st.inverters.S1.state = 'late'; });
  eq([s.inverters.find(i => i.sn === 'S1').status, s.inverters.find(i => i.sn === 'S1').late], ['online', true]);
});
test('not reporting is offline', async () => {
  const s = await snap('overview-two-shared-grid', (a, i, st) => quiet(st, 'S1'));
  eq(s.inverters.find(i => i.sn === 'S1').status, 'offline');
});
test('an inverter the answer does not list is offline', async () => {
  const s = await snap('overview-two-shared-grid', (a, i, st) => { delete st.inverters.M1; });
  // the main (model M1) comes first (SOLAR-938)
  eq(s.inverters.map(i => [i.sn, i.status]), [['M1', 'offline'], ['S1', 'online']]);
});

// ---- Header: Live, Delayed, Offline (R2), with the reason (R3) ---------------------------
test('normal minute reads Live', async () => {
  const s = await snap('overview-three-shared-offgrid');
  eq(ctx.plantStatus(s, at(s)).status, 'live');
});
test('Delayed with one not reporting: 1 of 3 not reporting', async () => {
  const s = await snap('overview-three-shared-offgrid', (a, i, st) => { quiet(st, 'S2'); st.status = 'delayed'; });
  const p = ctx.plantStatus(s, at(s));
  eq([p.status, p.word, p.detail], ['delayed', 'Delayed', '1 of 3 inverters, 2 min']);
});
test('Offline reads Offline, greyed', async () => {
  const s = await snap('overview-two-shared-grid', (a, i, st) => { quiet(st, 'S1'); quiet(st, 'M1'); st.status = 'offline'; st.reason = 'not_uploading'; st.faded = true; st.detail = { lastAt: a.lastTs - 7200 }; });
  const p = ctx.plantStatus(s, at(s));
  eq([p.status, p.word, p.faded], ['offline', 'Offline', true]);
});
test('Offline dates from the last upload the server counts, not the newest row (SOLAR-707 R3)', async () => {
  const s = await snap('overview-two-shared-grid', (a, i, st) => {
    st.status = 'offline'; st.reason = 'not_uploading';
    Object.values(st.inverters).forEach((v, k) => Object.assign(v, { state: 'not_reporting', readAt: a.lastTs - 7200 - k * 60 }));
    st.detail = { lastAt: a.lastTs - 7200 };   // the server's newest of them (plants.now_build)
  });
  const p = ctx.plantStatus(s, at(s));
  eq([p.old, p.last.getTime()], [true, (s.state.lastTs - 7200) * 1000]);
});
test('the reason takes the word when it says more: the login stopped', async () => {
  const s = await snap('overview-two-shared-grid', (a, i, st) => { st.status = 'offline'; st.reason = 'login_refused'; });
  eq(ctx.plantStatus(s, at(s)).word, 'Disconnected');
});
test('the brand down names the brand', async () => {
  const s = await snap('overview-two-shared-grid', (a, i, st) => { st.status = 'delayed'; st.reason = 'brand_down'; st.brand = 'SunSynk'; });
  eq(ctx.plantStatus(s, at(s)).word, 'SunSynk down');
});

test('a refused login shows at once, while the readings are still fresh (SOLAR-736)', async () => {
  const s = await snap('overview-two-shared-grid', (a, i, st) => { st.status = 'live'; st.reason = 'login_refused'; st.faded = true; });
  const p = ctx.plantStatus(s, at(s));
  eq([p.word, p.tone, p.faded], ['Disconnected', 'offline', true]);
});
test('the login line says what the plant says (SOLAR-697)', async () => {
  eq([ctx.loginWord('needs_reconnect', 'SunSynk'), ctx.loginWord('not_answering', 'SunSynk'), ctx.loginWord('not_answering', 'Test plants'), ctx.loginWord('ok', 'SunSynk')],
     [['Disconnected', 'bad'], ['SunSynk down', 'warn'], ['Test plants down', 'warn'], undefined]);
});

// ---- Equipment --------------------------------------------------------------------------
test('three inverters, shared battery, normal minute: nothing needs a look', async () => {
  const s = await snap('overview-three-shared-offgrid');
  const st = ctx.equipmentState(s, null, at(s));
  eq([issues(st), st.battTemp], [[], 29]);
});
test('two inverters, shared battery, normal minute: nothing needs a look', async () => {
  const s = await snap('overview-two-shared-grid');
  eq(issues(ctx.equipmentState(s, null, at(s))), []);
});
test('shared battery, no inverter reads a temperature: sensor not reading', async () => {
  const s = await snap('overview-three-shared-offgrid', (a, i) => { i.M1.battery.temperature = null; });
  eq(ctx.equipmentState(s, null, at(s)).badSensor, true);
});
test('separate batteries, one reads none (-100 at the brand): sensor not reading', async () => {
  const s = await snap('overview-two-shared-grid', a => { a.config.batteryBanks = 'per-inverter'; });
  eq(ctx.equipmentState(s, null, at(s)).badSensor, true);
});
// 45/46 °C is the server's (plants.batt_temp_word, SOLAR-794): the page follows its word
test('battery the server calls hot is hot, with its °C; one it does not is not', async () => {
  const hot = async (t, w) => { const s = await snap('overview-two-shared-grid', (a, i) => { Object.assign(i.M1.battery, { temperature: t, tempWord: w }); }); const st = ctx.equipmentState(s, null, at(s)); return [st.hot, st.battTemp]; };
  eq([await hot(46, 'hot'), await hot(45, null)], [[true, 46], [false, 45]]);
});
test('inverter not reporting: header and Equipment both name it', async () => {
  const s = await snap('overview-three-shared-offgrid', (a, i, st) => { quiet(st, 'S2'); st.status = 'delayed'; });
  eq([ctx.plantStatus(s, at(s)).detail, issues(ctx.equipmentState(s, null, at(s)))], ['1 of 3 inverters, 2 min', ['Inverter 3 isn’t reporting']]); // named by its role: its model is S3 (SOLAR-938)
});
// Recorded 2026-10-29 05:17 on 538820: a battery answer came back empty (0 V, 0 %, 0 °C)
// between normal minutes at 76 % and 25.8 °C. The poller now stores its live fields as
// unknown (SOLAR-231), so the master's battery reads null for that minute.
test('empty battery answer: no sensor warning, no 0 °C, plant charge from the slave', async () => {
  const s = await snap('overview-two-shared-grid', (a, i) => { Object.assign(i.M1.battery, { soc: null, temperature: null, voltage: null, current: null, power: null, signedPower: null }); });
  const st = ctx.equipmentState(s, null, at(s));
  eq([issues(st), st.battTemp, s.aggregate.battSoc], [[], null, 99]);
});

test('empty battery answer on a plant with one battery inverter shows no charge, not 0 %', async () => {
  const s = await snap('overview-two-shared-grid', (a, i) => {
    a.inverters = [i.M1]; a.totals.soc = null;
    Object.assign(i.M1.battery, { soc: null, temperature: null, voltage: null, current: null, power: null, signedPower: null });
  });
  eq([s.aggregate.battSoc, issues(ctx.equipmentState(s, null, at(s)))], [null, []]);
});

test('Equipment takes who is reporting from its own answer (SOLAR-802)', async () => {
  const s = await snap('overview-three-shared-offgrid', (a, i) => { i.S2.state = 'not_reporting'; });
  eq(issues(ctx.equipmentState(s, null, at(s))), ['Inverter 3 isn’t reporting']);
});

// ---- Panels -----------------------------------------------------------------------------
// The judging and the final state are the server's (plants.string_check, scripts/string-check-test.mjs,
// SOLAR-794, SOLAR-817): the page words the state, lists the strings flagged and the inverters not reporting.
const health = (state, alert2 = null, more = {}) => ({ todayKwh: 14.37, historyDays: 14, minDays: 7, minKwh: 2, state, silent: [], night: false, ...more, inverters: [
  { sn: 'M1', strings: [{ no: 2, todayKwh: 7.83, todayInvShare: 1, usualInvShare: 1, todayPlantShare: 0.5449, usualPlantShare: 0.5254, alert: alert2 }], battFull: false },
  { sn: 'S1', strings: [{ no: 2, todayKwh: 6.54, todayInvShare: 1, usualInvShare: 1, todayPlantShare: 0.4554, usualPlantShare: 0.4746, alert: null }], battFull: false }] });
test('panels: the state is the server\'s', async () => {
  const s = await snap('overview-two-shared-grid');
  eq(['learning', 'normal', 'resting', 'unchecked'].map(x => ctx.panelsVerdict(health(x), s, at(s)).state), ['learning', 'normal', 'resting', 'unchecked']);
});
test('panels: a string the server says made nothing alerts and counts as not working', async () => {
  const s = await snap('overview-two-shared-grid');
  const v = ctx.panelsVerdict(health('alert', 'nothing'), s, at(s));
  eq([v.state, v.alerts.map(x => x.kind), v.lines.find(l => l.sn === 'M1').sub], ['alert', ['nothing'], '0 of 1 strings working']);
});
test('panels: an inverter the server says is not reporting has no kWh on its line', async () => {
  const s = await snap('overview-two-shared-grid', (a, i, st) => quiet(st, 'S1'));
  const v = ctx.panelsVerdict(health('silent', null, { silent: ['S1'] }), s, at(s));
  eq([v.state, v.silent.map(x => x.sn), v.lines.find(l => l.sn === 'S1').kwh], ['silent', ['S1'], null]);
});
test('panels: night is the server\'s', async () => {
  const s = await snap('overview-two-shared-grid');
  eq([ctx.panelsVerdict(health('dull', null, { night: true }), s, at(s)).night, ctx.equipmentState(s, null, at(s)).night], [true, false]);
});
test('panels: a string the alert step says stopped is named with its plant time, in the issues too; not on a quiet inverter (SOLAR-805)', async () => {
  const s = await snap('overview-two-shared-grid');
  // 08:00 UTC is 10:00 at the plant (Africa/Harare); deadSince is in seconds
  const dead = (h, sn) => { h.inverters.find(i => i.sn === sn).strings[0].deadSince = 1796544000; return h; };
  const st = ctx.equipmentState(s, dead(health('normal'), 'M1'), at(s));
  const name = ctx.invName(s.inverters.find(i => i.sn === 'M1'));
  const q = await snap('overview-two-shared-grid', (a, i, x) => quiet(x, 'S1'));
  eq([st.stopped.map(x => x.inv.sn + ' ' + x.no), st.stoppedLine, issues(st).filter(t => /stopped/.test(t)),
      ctx.equipmentState(q, dead(health('silent', null, { silent: ['S1'] }), 'S1'), at(q)).stopped.length],
     [['M1 2'], name + ', panels on string 2 stopped at 10:00', [name + ', panels on string 2 stopped at 10:00'], 0]);
});
test('SunSynk\'s parallel role in words; a model name is not a role (SOLAR-936, pick 5)', async () => {
  eq(['M1', 'S2', 'S3', 'SUNSYNK-5K-SG04LP1', null].map(ctx.invRole), ['Main', 'Second', 'Third', null, null]);
  // the name is the server's (SOLAR-937); an answer without one shows the serial
  eq([ctx.invName({ sn: 'B', alias: 'B', name: 'Inverter 2' }), ctx.invName({ sn: 'C', alias: 'C' })], ['Inverter 2', 'C']);
});
test('panels: a stopped string shown after the check counts as not working and leaves the alert\'s comparison alone (SOLAR-805)', async () => {
  const s = await snap('overview-two-shared-grid');
  const h = health('alert', 'low');
  h.inverters[0].strings.push({ no: 3, todayKwh: 0, deadSince: 1796544000 });
  const v = ctx.panelsVerdict(h, s, at(s));
  eq([v.alerts[0].multi, v.lines.find(l => l.sn === 'M1').sub], [false, '1 of 2 strings working']);
});
test('panels: a stopped string flagged "made nothing" too is one issue, the stopped one (SOLAR-805)', async () => {
  const s = await snap('overview-two-shared-grid');
  const h = health('alert', 'nothing');
  h.inverters[0].strings[0].deadSince = 1796544000;
  eq(issues(ctx.equipmentState(s, h, at(s))).filter(t => /string 2/.test(t)).length, 1);
});

// ---- Equipment list after a failed ask (SOLAR-827) ---------------------------------------
test('a failed refresh keeps the plant\'s last list; with none yet, the tab says it couldn\'t load', async () => {
  const last = { p: 7, l: { inverters: [{ sn: 'M1' }], battery: null } };
  eq([ctx.listAfterFail(last, 7) === last, ctx.listAfterFail(last, 8), ctx.listAfterFail(null, 7), ctx.listAfterFail({ p: 7, l: false }, 7)],
     [true, { p: 8, l: false }, { p: 7, l: false }, { p: 7, l: false }]);
});

let fail = 0, gaps = 0;
for (const c of cases) {
  let err = null, ok;
  try { ok = await c.fn(); } catch (e) { err = e; }
  if (err) { fail++; console.log(`FAIL  ${c.name}: ${err.message}`); }
  else if (c.gap) {
    if (ok === true) console.log(`FIXED ${c.name}: passes now, remove its gap mark`);
    else { gaps++; console.log(`GAP   ${c.name}: ${c.gap}`); }
  }
  else console.log(`PASS  ${c.name}`);
}
console.log(`${cases.length - fail - gaps} passed, ${fail} failed, ${gaps} known gaps`);
process.exit(fail ? 1 : 0);
