#!/usr/bin/env node
// SOLAR-856 hotfix: production's PostgREST role loads pg-safeupdate, which refuses a DELETE or UPDATE
// with no WHERE ("DELETE requires a WHERE clause"). The local tests call functions as postgres, so
// they never see it: v0.78.81 broke job-check this way. Every function body in supabase/schemas
// must give each DELETE and UPDATE a WHERE (`where true` when every row is meant).
//   node scripts/where-check.mjs
// Exit 0: none found. Exit 1: each one is listed with its file and line.
import fs from 'node:fs';
import path from 'node:path';

const ROOT = path.join(process.cwd(), 'supabase', 'schemas');
const files = fs.readdirSync(ROOT, { recursive: true }).filter((f) => f.endsWith('.sql')).map((f) => path.join(ROOT, f));
const bad = [];
for (const file of files) {
  // comments out, string literals blanked (keeping line breaks), so only real statements are read
  const text = fs.readFileSync(file, 'utf8')
    .replace(/--[^\n]*/g, '')
    .replace(/'(?:[^']|'')*'/g, (s) => s.replace(/[^\n]/g, ' '));
  let at = 0;
  for (const stmt of text.split(';')) {
    const line = text.slice(0, at).split('\n').length;
    at += stmt.length + 1;
    const m = stmt.match(/\bdelete\s+from\b|\bupdate\s+(?!of\b)[\w."]+(?:\s+(?:as\s+)?\w+)?\s+set\b/i);
    if (!m || /\bwhere\b/i.test(stmt.slice(m.index))) continue;
    bad.push(`${path.relative(process.cwd(), file)}:${line + stmt.slice(0, m.index).split('\n').length - 1}: ${m[0].replace(/\s+/g, ' ')} with no WHERE`);
  }
}
for (const b of bad) console.error(b);
console.log(bad.length ? `FAIL  ${bad.length} DELETE/UPDATE with no WHERE (pg-safeupdate refuses them through PostgREST)` : `ok    every DELETE/UPDATE in ${files.length} schema files has a WHERE`);
process.exit(bad.length ? 1 : 0);
