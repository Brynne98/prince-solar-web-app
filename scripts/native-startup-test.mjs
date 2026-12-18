import { readFileSync } from 'node:fs';
import { psql } from './local-db.mjs';

const startup = psql(readFileSync(new URL('./sql/native-startup-tests.sql', import.meta.url), 'utf8'));
console.log(startup.stderr);
if (startup.status !== 0 || !startup.stderr.includes('Native startup passed')) process.exit(1);
