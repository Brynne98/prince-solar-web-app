#!/usr/bin/env node
// SOLAR-937: private.inv_name, the name alerts and the app give an inverter, is the name the
// Equipment page gave it before the server held the rule (v0.78.148's invName, below), over the
// list in the page's order (SOLAR-938's main first, below); email_plant_inverters lists them in that order. Plants made inside one
// transaction, rolled back. LOCAL database only (STATE_DB_URL, local-db.mjs). Exit 0: every case right.
import { psql } from './local-db.mjs';

// the page's rule as v0.78.148 shipped it (public/tabs.jsx, SOLAR-936), over the page's list order:
// api_equipment's (ord, missing last, then serial), then SOLAR-938's withInverters (public/data.jsx):
// main first by role when every model is one (M1, S2-S4), a stable sort
function pageName(inv, order) {
  if (inv.alias && inv.alias !== inv.sn) return inv.alias;
  const k = order ? order.indexOf(inv.sn) : -1;
  return 'Inverter ' + (k >= 0 ? k + 1 : inv.sn);
}
const listOrder = invs => {
  const server = [...invs].sort((a, b) => (a.ord ?? 9999) - (b.ord ?? 9999) || (a.sn < b.sn ? -1 : a.sn > b.sn ? 1 : 0))
    .map(i => ({ ...i, model: i.model || '—' }));
  const shown = server.every(i => /^(M1|S[2-4])$/.test(i.model)) ? [...server].sort((x, y) => x.model[1] - y.model[1]) : server;
  return shown.map(i => i.sn);
};

// each plant's inverters as the meta table holds them; alias as the page got it (api_equipment: alias, else the serial)
const PLANTS = {
  three: [{ sn: '937C', ord: 1, alias: null }, { sn: '937A', ord: null, alias: 'Garage' }, { sn: '937B', ord: 2, alias: '937B' },
          { sn: '937D', ord: null, alias: '' }],
  tie: [{ sn: '937F', ord: null, alias: null }, { sn: '937E', ord: null, alias: null }],
  one: [{ sn: '937G', ord: null, alias: null }],
  oneNamed: [{ sn: '937H', ord: 1, alias: 'Shed' }],
  // as 495944: the brand lists a second unit before the main
  roles: [{ sn: '937J', ord: 1, model: 'S2' }, { sn: '937K', ord: 2, model: 'S3' }, { sn: '937I', ord: 3, model: 'M1' }],
  // one model not a role the app names: the brand's order stays
  someRoles: [{ sn: '937M', ord: 1, model: 'S2' }, { sn: '937L', ord: 2, model: 'M2' }, { sn: '937N', ord: 3, model: 'M1' }],
  noModel: [{ sn: '937P', ord: 1, model: 'S2' }, { sn: '937O', ord: 2, model: null }],
};
const q = (v) => v == null ? 'null' : `'${String(v).replace(/'/g, "''")}'`;
const sql = ['begin;', 'create temp table got (plant text, sn text, name text, lone text, listed int);'];
for (const [key, invs] of Object.entries(PLANTS)) {
  sql.push(`do $$ declare p bigint := plants.plant_for('sunsynk', ${q('937' + key)}); begin
    ${invs.map(i => `insert into private.inverters (sn, plant_id) values (${q(i.sn)}, p);
    insert into private.meta (sn, plant_id, alias, ord, model) values (${q(i.sn)}, p, ${q(i.alias)}, ${i.ord ?? 'null'}, ${q(i.model)});`).join('\n    ')}
    insert into got select ${q(key)}, e.sn, private.inv_name(p, e.sn), private.inv_name(p, e.sn, false), (row_number() over ())::int
      from public.email_plant_inverters(p) e;
    -- an inverter no longer on the plant: its serial, named on a plant of two or more, as before
    if private.inv_name(p, '937gone', false) is distinct from (case when ${invs.length} > 1 then 'Inverter 937gone' end) then
      raise exception 'a removed inverter on % reads %', ${q(key)}, private.inv_name(p, '937gone', false);
    end if;
    if (select count(*) from got where plant = ${q(key)}) <> (select count(*) from public.email_plant_inverters(p) e where e.name = private.inv_name(p, e.sn)) then
      raise exception 'email_plant_inverters names differ on %', ${q(key)};
    end if;
  end $$;`);
}
sql.push(`select coalesce(json_agg(got order by plant, listed), '[]') from got;`, 'rollback;');
const r = psql(sql.join('\n'), ['-At']);
if (r.status !== 0) { console.error(r.stderr); process.exit(1); }
const rows = JSON.parse(r.stdout.trim());

let fails = 0, n = 0;
const eq = (what, got, want) => { n++; if (JSON.stringify(got) !== JSON.stringify(want)) { fails++; console.error(`FAIL ${what}: got ${JSON.stringify(got)}, want ${JSON.stringify(want)}`); } };
for (const [key, invs] of Object.entries(PLANTS)) {
  const order = listOrder(invs), mine = rows.filter(x => x.plant === key);
  eq(`${key}: email list order`, mine.map(x => x.sn), order);
  for (const inv of invs) {
    const page = pageName({ sn: inv.sn, alias: inv.alias || inv.sn }, order);
    const row = mine.find(x => x.sn === inv.sn) || {};
    eq(`${key} ${inv.sn}: name`, row.name, page);
    // a string alert on a one-inverter plant names none, as the page words it
    eq(`${key} ${inv.sn}: string alert name`, row.lone, invs.length > 1 ? page : null);
  }
}
console.log(`${n - fails}/${n} inverter name checks pass`);
process.exit(fails ? 1 : 0);
