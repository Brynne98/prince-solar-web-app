#!/usr/bin/env node
// SOLAR-937: private.inv_name, the name alerts and the app give an inverter, is the name the
// Equipment page gave it before the server held the rule (v0.78.148's invName, below), over the
// list in Equipment's order; email_plant_inverters lists them in that order. Plants made inside one
// transaction, rolled back. LOCAL database only (STATE_DB_URL, local-db.mjs). Exit 0: every case right.
import { psql } from './local-db.mjs';

// the page's rule as v0.78.148 shipped it (public/tabs.jsx, SOLAR-936), with Equipment's list order
// (api_equipment: ord, missing last, then serial)
function pageName(inv, order) {
  if (inv.alias && inv.alias !== inv.sn) return inv.alias;
  const k = order ? order.indexOf(inv.sn) : -1;
  return 'Inverter ' + (k >= 0 ? k + 1 : inv.sn);
}
const listOrder = invs => [...invs].sort((a, b) => (a.ord ?? 9999) - (b.ord ?? 9999) || (a.sn < b.sn ? -1 : a.sn > b.sn ? 1 : 0)).map(i => i.sn);

// each plant's inverters as the meta table holds them; alias as the page got it (api_equipment: alias, else the serial)
const PLANTS = {
  three: [{ sn: '937C', ord: 1, alias: null }, { sn: '937A', ord: null, alias: 'Garage' }, { sn: '937B', ord: 2, alias: '937B' },
          { sn: '937D', ord: null, alias: '' }],
  tie: [{ sn: '937F', ord: null, alias: null }, { sn: '937E', ord: null, alias: null }],
  one: [{ sn: '937G', ord: null, alias: null }],
  oneNamed: [{ sn: '937H', ord: 1, alias: 'Shed' }],
};
const q = (v) => v == null ? 'null' : `'${String(v).replace(/'/g, "''")}'`;
const sql = ['begin;', 'create temp table got (plant text, sn text, name text, lone text, listed int);'];
for (const [key, invs] of Object.entries(PLANTS)) {
  sql.push(`do $$ declare p bigint := plants.plant_for('sunsynk', ${q('937' + key)}); begin
    ${invs.map(i => `insert into private.inverters (sn, plant_id) values (${q(i.sn)}, p);
    insert into private.meta (sn, plant_id, alias, ord) values (${q(i.sn)}, p, ${q(i.alias)}, ${i.ord ?? 'null'});`).join('\n    ')}
    insert into got select ${q(key)}, e.sn, private.inv_name(p, e.sn), private.inv_name(p, e.sn, false), (row_number() over ())::int
      from public.email_plant_inverters(p) e;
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
