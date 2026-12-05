#!/usr/bin/env node
// SOLAR-813: history.check_queue with 500 inverters under its stated limit (scripts/sql/history-check-timing.sql).
// LOCAL database only (STATE_DB_URL, local-db.mjs). Exit 0 when under the limit.
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { psql } from './local-db.mjs';

const file = path.join(path.dirname(fileURLToPath(import.meta.url)), 'sql/history-check-timing.sql');
const r = psql(fs.readFileSync(file, 'utf8'));
process.stdout.write(r.stderr.split('\n').filter((l) => /check_queue|FAIL|ERROR/.test(l)).join('\n') + '\n');
process.exit(r.status === 0 ? 0 : 1);
