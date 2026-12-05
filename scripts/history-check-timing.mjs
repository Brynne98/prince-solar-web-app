#!/usr/bin/env node
// SOLAR-813: history.check_queue with 500 inverters under its stated limit (scripts/sql/history-check-timing.sql).
// LOCAL database only (STATE_DB_URL, local-db.mjs). Exit 0 when under the limit.
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { psql } from './local-db.mjs';

// SOLAR-813 (2): and runs cut by their budget keep their progress (sql/history-check-prodlike.sql, 47 plants).
let failed = false;
for (const f of ['sql/history-check-timing.sql', 'sql/history-check-prodlike.sql']) {
  const r = psql(fs.readFileSync(path.join(path.dirname(fileURLToPath(import.meta.url)), f), 'utf8'));
  process.stdout.write(r.stderr.split('\n').filter((l) => /check_queue|FAIL|ERROR/.test(l)).join('\n') + '\n');
  if (r.status !== 0) failed = true;
}
process.exit(failed ? 1 : 0);
