#!/usr/bin/env node
// SOLAR-790 step 4 part 2: the 14-day history check, a plant's first minute and "read before" once
// minutes are kept 8 days (scripts/sql/history-check-past-keep-tests.sql). LOCAL database only, at the
// newest migration (STATE_DB_URL, local-db.mjs). One transaction, rolled back. Exit 0: all held.
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { psql } from './local-db.mjs';

const r = psql(fs.readFileSync(path.join(path.dirname(fileURLToPath(import.meta.url)), 'sql/history-check-past-keep-tests.sql'), 'utf8'));
console.log(r.stderr.split('\n').filter((l) => /ok |FAIL|ERROR/.test(l)).map((l) => l.replace(/^psql:[^:]+:\d+: (WARNING|ERROR):\s*/, '')).join('\n'));
process.exit(r.status === 0 ? 0 : 1);
