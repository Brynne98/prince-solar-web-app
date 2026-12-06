// Card layout of the emails: reports keep their side-by-side cards on a phone; alerts have none
// since SOLAR-415 (one box of rows instead), whatever their labels' length. Moved here from
// scripts/card-tests.mts, which could no longer load email.ts under Node (SOLAR-680).
//   npx --yes deno@2.5.6 test --node-modules-dir=none supabase/functions/_shared/email_cards_test.ts
import { assertEquals } from "jsr:@std/assert@1";
import { brandDown, plantEvent, report } from "./email.ts";

const bank = (names: string[]) => plantEvent("Home", 538820, "SunSynk", { kind: "bank_drift", banks: names.map((name, i) => ({ name, chargePct: 70 - i * 12 })) });
const cases: [name: string, html: string, wantStack: boolean, cards: number][] = [
  ["grid down, short labels", plantEvent("Home", 538820, "SunSynk", { kind: "grid_down", at: "14:32", chargePct: 62 }).html, false, 0],
  ["grid back, 8-char value ", plantEvent("Home", 538820, "SunSynk", { kind: "grid_back", since: "14:32", at: "16:05", lasted: "123h 45m" }).html, false, 0],
  ["grid back, 9-char value ", plantEvent("Home", 538820, "SunSynk", { kind: "grid_back", since: "14:32", at: "16:05", lasted: "1234h 45m" }).html, false, 0],
  ["banks, short names", bank(["Garage", "Kitchen"]).html, false, 0],
  ["banks, 13-char name ", bank(["ABCDEFGHIJKLM", "Kitchen"]).html, false, 0],
  ["banks, 14-char name ", bank(["ABCDEFGHIJKLMN", "Kitchen"]).html, false, 0],
  ["banks, serial names", bank(["Inverter 2508290475", "Inverter 2512082438"]).html, false, 0],
  ["banks, three short", bank(["Garage", "Kitchen", "Roof"]).html, false, 0],
  ["string dead, long label", plantEvent("Home", 538820, "SunSynk", { kind: "string_dead", string: "String 3", inverter: "Inverter 2512082438", since: "11:40" }).html, false, 0],
  ["battery hot", plantEvent("Home", 538820, "SunSynk", { kind: "batt_hot", at: "13:20", tempC: 47, limitC: 45 }).html, false, 0],
  ["brand down", brandDown("Home", 538820, "SunSynk", "09:10").html, false, 0],
  ["report, never stacks", report({ period: "week", label: "6 – 12 Oct 2026", prevLabel: "last week", plant: "Home", plantId: 538820, madeKwh: 191, homeKwh: 209, importKwh: 47, exportKwh: null, independencePct: 77, savedRand: 495, change: { made: { as: "pct", pct: 4 } } }).html, false, 5],
];

for (const [name, html, wantStack, cards] of cases) {
  Deno.test(`email cards: ${name.trim()}`, () => {
    const stacking = (html.match(/class="card flow"/g) ?? []).length;
    const boxes = (html.match(/display:inline-block;width:49%/g) ?? []).length;
    assertEquals([boxes, stacking], [cards, wantStack ? cards : 0]);
  });
}
