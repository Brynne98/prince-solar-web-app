#!/usr/bin/env node
// SOLAR-746, SOLAR-747: the same figures from the functions of an earlier commit and from the ones
// in the database. LOCAL database only, at the newest migration (STATE_DB_URL, local-db.mjs).
//   node scripts/figures-same.mjs --old <commit> [--break <function> <from> <to>] [--keep <folder>]
// scripts/sql/figures-same.sql runs twice, each time in one transaction that is rolled back: once
// after the functions that changed since <commit> are put back, once with the database's own. Each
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
const git = (...a) => execFileSync('git', a, { cwd: REPO, encoding: 'utf8', maxBuffer: 1 << 26 });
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
const run = (what, pre) => {
  const out = path.join(dir, `${what}.txt`);
  const r = psql(`begin;\n${pre}\n${helpers}\n${scenario}\nrollback;`, ['-At', '-o', out]);
  if (r.status !== 0) { console.error(`${what}: ${r.stderr.split('\n').filter((l) => /ERROR|CONTEXT|LINE/.test(l)).join('\n') || r.stderr}`); process.exit(1); }
  // a sum added up in another order differs in its 15th digit; kWh to a billionth here
  return readFileSync(out, 'utf8').split('\n').filter((x) => x.includes('\t'))
    .map((x) => x.replace(/(?<=[:[ ,])-?\d+\.\d{9,}(?:e[-+]\d+)?|(?<=[:[ ,])-?\d+(?:\.\d+)?e-\d+/g, (n) => String(+(+n).toFixed(9))));
};
const a = run('old', put), b = run('new', change);
if (!keep) rmSync(dir, { recursive: true });
let bad = a.length === b.length ? 0 : 1;
const by = {};
a.forEach((x, i) => {
  const [label, ja] = x.split('\t'), [lb, jb] = (b[i] ?? '\t').split('\t');
  const k = label.replace(/ [^ ]*$/, ''); by[k] ??= [0, 0]; by[k][0]++;
  if (x === b[i]) return;
  bad++; by[k][1]++;
  if (bad > 12) return;
  console.error(`DIFFERENT  ${label}${lb === label ? '' : ` / ${lb}`}`);
  try {
    const walk = (p, u, v) => { if (JSON.stringify(u) === JSON.stringify(v)) return;
      if (u && v && typeof u === 'object' && typeof v === 'object') { for (const q of new Set([...Object.keys(u), ...Object.keys(v)])) walk(`${p}.${q}`, u[q], v[q]); return; }
      console.error(`   ${p}: ${JSON.stringify(u)} then ${JSON.stringify(v)}`); };
    walk('', JSON.parse(ja), JSON.parse(jb));
  } catch { console.error(ja, jb); }
});
for (const [k, [n, d]] of Object.entries(by)) console.log(`${d ? 'FAIL' : 'ok  '}  ${k}: ${n} lines${d ? `, ${d} different` : ''}`);
console.log(`${changed.length} functions changed since ${old}; ${a.length} lines, ${bad ? `${bad} different` : 'all the same'}`);
process.exit(bad ? 1 : 0);
