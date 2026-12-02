#!/usr/bin/env node
// SOLAR-757: error reports kept under a year; a removed user's brand tokens go too. Runs
// scripts/sql/retention-tests.sql on a local database at the newest migration (scripts/local-db.mjs).
// Exit 0: every check passed. Exit 1: a check failed or the SQL broke.
import { readFileSync } from 'node:fs';
import path from 'node:path';
import { REPO, psql } from './local-db.mjs';

const r = psql(readFileSync(path.join(REPO, 'scripts/sql/retention-tests.sql'), 'utf8'));
const lines = (r.stderr || '').split('\n').filter((l) => /WARNING:\s+(ok |FAIL)|ERROR|LINE|fatal/i.test(l))
  .map((l) => l.replace(/^psql:[^:]+:\d+: /, '').replace(/^WARNING:\s*/, ''));
console.log(lines.join('\n') || (r.error ? String(r.error) : '(no output)'));
const failed = lines.some((l) => /^FAIL/.test(l)) || !lines.includes('ok  end of checks');
process.exit(r.status === 0 && !failed ? 0 : 1);
