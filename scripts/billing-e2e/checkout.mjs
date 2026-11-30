// A Paystack TEST card page is finished by hand: Paystack's checkout puts a bot check in front of
// headless browsers, so it is not scripted. checkout() writes the page and the option to choose
// (Success | Bank Authentication | Declined | abandon) to E2E_PAGES (one JSON line each), then waits
// until Paystack's own record of the try says it ended. Answers Paystack's status
// ('success', 'failed', 'abandoned' when left alone for E2E_PAGE_WAIT_MS).
import fs from 'node:fs';
import { ps, sleep } from './lib.mjs';

const FILE = process.env.E2E_PAGES || '/dev/stdout';
const WAIT = Number(process.env.E2E_PAGE_WAIT_MS || 600000);

export async function checkout(url, reference, option = 'Success') {
  fs.appendFileSync(FILE, JSON.stringify({ url, reference, option, at: new Date().toISOString() }) + '\n');
  if (option === 'abandon') return 'abandoned';
  const end = Date.now() + WAIT;
  while (Date.now() < end) {
    const t = (await ps('GET', `/transaction/verify/${reference}`)).data;
    if (t && ['success', 'failed', 'reversed'].includes(t.status)) return t.status;
    await sleep(3000);
  }
  return 'abandoned';
}
