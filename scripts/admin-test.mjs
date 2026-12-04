#!/usr/bin/env node
// SOLAR-541, SOLAR-712: the admin page's functions. On a local database at the newest migration
// (scripts/local-db.mjs). The file opens its own transaction and rolls it back.
// Exit 0: it ran to its "all N checks passed" line. Exit 1: it did not.
import path from 'node:path';
import { REPO, psql } from './local-db.mjs';

const r = psql(undefined, ['-v', 'AUTOCOMMIT=off', '-f', path.join(REPO, 'scripts/sql/admin-tests.sql')]);
const err = r.stderr || '';
// the summary line as well as the status: a file cut short, or with no checks, exits 0 too
const done = err.match(/all ([1-9]\d*) checks passed/);
if (r.status === 0 && done) { console.log(`ok    admin-tests: ${done[1]} checks`); process.exit(0); }
console.log('FAIL  admin-tests');
console.log(r.error ? String(r.error) : err.split('\n').filter((l) => l && !/NOTICE:\s+ok\s/.test(l)).join('\n'));
process.exit(1);
