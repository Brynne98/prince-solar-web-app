#!/usr/bin/env node
// SOLAR-746, SOLAR-747: the same figures from the functions of an earlier commit and from the ones
// in the database. LOCAL database only, at the newest migration (STATE_DB_URL, local-db.mjs).
//   node scripts/figures-same.mjs --old <commit> [--break <function> <from> <to>] [--keep <folder>]
// scripts/sql/figures-same.sql runs twice, each time in one transaction that is rolled back: once
// after the functions that changed since <commit> are put back, once with the database's own; its last
// part a third time, the new functions put in half way, over what the old ones kept. Each
// line it prints is a plant's whole answer, its kept sums, its day rows and what the emails read.
// --break: the second run with one function's text changed, to see that a difference is found.
// Exit 0: every line the same. Exit 1: one was not, or a run failed.
import { execFileSync } from 'node:child_process';
import { mkdtempSync, readFileSync, rmSync } from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { REPO, psql } from './local-db.mjs';

const arg = (n) => { const i = process.argv.indexOf(`--${n}`); return i < 0 ? null : process.argv.slice(i + 1); };
const old = arg('old')?.[0], broken = arg('break'), keep = arg('keep')?.[0];
if (!old) { console.error('--old <commit>'); process.exit(1); }
const git = (...a) => execFileSync('git', a, { cwd: REPO, encoding: 'utf8', maxBuffer: 1 << 26, stdio: ['ignore', 'pipe', 'ignore'] });
const DIR = 'supabase/schemas/functions';
const changed = git('diff', '--name-only', '--no-renames', old, '--', DIR).split('\n').filter(Boolean);
const nameOf = (f) => f.slice(DIR.length + 1, -4).split('/');
const oldText = (f) => { try { return git('show', `${old}:${f}`); } catch { return null; } };
const put = [
  `do $$ declare f record; begin for f in select p.oid::regprocedure as fn, case p.prokind when 'p' then 'procedure' else 'function' end as kind
     from pg_proc p where (p.pronamespace::regnamespace::text, p.proname::text) in (${changed.map((f) => `('${nameOf(f)[0]}', '${nameOf(f)[1]}')`).join(', ') || "('','')"})
     loop execute format('drop %s %s', f.kind, f.fn); end loop; end $$;`,
  ...changed.map(oldText).filter(Boolean),
].join('\n');

const helpers = readFileSync(path.join(REPO, 'scripts/sql/plant-state-journey-tests.sql'), 'utf8')
  .split('-- G1: grid now')[0].replace(/^begin;$/m, '');
const scenario = readFileSync(path.join(REPO, 'scripts/sql/figures-same.sql'), 'utf8');
let change = '';
if (broken) {
  const [fn, from, to] = broken, f = `${DIR}/${fn.replace('.', '/')}.sql`, t = readFileSync(path.join(REPO, f), 'utf8');
  if (!t.includes(from)) { console.error(`${fn} has no "${from}"`); process.exit(1); }
  change = t.replace(from, to);
}
const dir = keep ?? mkdtempSync(path.join(os.tmpdir(), 'figures-same-'));
const run = (what, pre, sql) => {
  const out = path.join(dir, `${what}.txt`);
  const r = psql(`begin;\n${pre}\n${helpers}\n${sql}\nrollback;`, ['-At', '-o', out]);
  if (r.status !== 0) { console.error(`${what}: ${r.stderr.split('\n').filter((l) => /ERROR|CONTEXT|LINE/.test(l)).join('\n') || r.stderr}`); process.exit(1); }
  // a sum added up in another order differs in its 15th digit; kWh to a billionth here
  return readFileSync(out, 'utf8').split('\n').filter((x) => x.includes('\t'))
    .map((x) => x.replace(/(?<=[:[ ,])-?\d+\.\d{9,}(?:e[-+]\d+)?|(?<=[:[ ,])-?\d+(?:\.\d+)?e-\d+/g, (n) => String(+(+n).toFixed(9))));
};
const now = changed.map((f) => { try { return readFileSync(path.join(REPO, f), 'utf8'); } catch { return ''; } }).join('\n');
const drop = put.slice(0, put.indexOf('end $$;') + 7);
const a = run('old', put, scenario), b = run('new', change, scenario);
// the third: only the plants saved by the old functions and built on by the new ones
const [first, rest] = scenario.split('-- CASES\n'), last = rest.split('-- CASES END\n')[1];
const c = run('switched', put, first + last.replace('-- SWITCH', () => `${drop}\n${now}`)), sw = a.filter((x) => x.startsWith('switch '));
if (!keep) rmSync(dir, { recursive: true });
let bad = 0;
const by = {};
// the past days' stamp is made another way: it changes once, at the switch (a kept day graph is asked again)
const stamp = (x) => x.replace(/"newRev": (true|false)/, '"newRev": 0');
for (const [what, o, x] of [['new', a, b], ['switched', sw.map(stamp), c.map(stamp)]]) {
  if (!o.length || x.length !== o.length) { console.error(`${what}: ${x.length} lines, ${o.length} from the old`); bad++; }
  o.forEach((u, i) => {
    const [label, ju] = u.split('\t'), [lv, jv] = (x[i] ?? '\t').split('\t');
    const k = `${label.replace(/ [^ ]*$/, '')}${what === 'new' ? '' : ', switched half way'}`;
    by[k] ??= [0, 0]; by[k][0]++;
    if (u === x[i]) return;
    bad++; by[k][1]++;
    if (bad > 12) return;
    console.error(`DIFFERENT  ${k}: ${label}${lv === label ? '' : ` / ${lv}`}`);
    try {
      const walk = (p, m, n) => { if (JSON.stringify(m) === JSON.stringify(n)) return;
        if (m && n && typeof m === 'object' && typeof n === 'object') { for (const q of new Set([...Object.keys(m), ...Object.keys(n)])) walk(`${p}.${q}`, m[q], n[q]); return; }
        console.error(`   ${p}: ${JSON.stringify(m)} then ${JSON.stringify(n)}`); };
      walk('', JSON.parse(ju), JSON.parse(jv));
    } catch { console.error(ju, jv); }
  });
}
for (const [k, [n, d]] of Object.entries(by)) console.log(`${d ? 'FAIL' : 'ok  '}  ${k}: ${n} lines${d ? `, ${d} different` : ''}`);
console.log(`${changed.length} functions changed since ${old}; ${a.length} lines, ${bad ? `${bad} different` : 'all the same'}`);
process.exit(bad ? 1 : 0);
