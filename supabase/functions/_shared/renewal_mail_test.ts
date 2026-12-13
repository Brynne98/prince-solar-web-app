// The yearly renewal notice (SOLAR-755): it names what is charged on the billing date, so a
// change booked for that day is named, not the plan that ends then.
import { assertEquals } from "jsr:@std/assert@1";
import { mail, type MailInput } from "./text.ts";

const heads = (over: Record<string, unknown>) => {
  const m = mail({ key: "renewal_soon", state: { plan: "family", plan_name: "Family", interval: "year", next_plan: "family",
    next_plan_name: "Family", next_interval: "year", next_amount_minor: 199000, currency: "ZAR", locale: "en-ZA",
    time_zone: "Africa/Johannesburg", next_charge_at: "2027-12-01T08:00:00Z", period_end: "2027-12-01T08:00:00Z", plants: [], prices: [], ...over } } as unknown as MailInput)!;
  const hero = m.parts.flatMap((p) => "hero" in p && p.hero ? [`${p.hero.label} ${p.hero.value.replace(/\s/g, " ")} ${p.hero.sub}`] : []);
  return [m.subject, m.title, ...hero];
};

Deno.test("renewal notice: the same plan, yearly", () =>
  assertEquals(heads({}), ["Your yearly Family plan renews on 1 Dec 2027", "Family plan renews on 1 Dec 2027", "We charge R1 990 on 1 Dec 2027"]));
Deno.test("renewal notice: a smaller plan booked", () =>
  assertEquals(heads({ next_plan: "home", next_plan_name: "Home", next_amount_minor: 99000 }), ["You move to Home on 1 Dec 2027", "You move to Home on 1 Dec 2027", "We charge R990 on 1 Dec 2027"]));
Deno.test("renewal notice: monthly booked", () =>
  assertEquals(heads({ next_interval: "month", next_amount_minor: 19900 }), ["Family is paid monthly from 1 Dec 2027", "Family is paid monthly from 1 Dec 2027", "We charge R199 on 1 Dec 2027"]));
Deno.test("renewal notice: a smaller plan, monthly, booked", () =>
  assertEquals(heads({ next_plan: "home", next_plan_name: "Home", next_interval: "month", next_amount_minor: 9900 }),
    ["You move to Home, paid monthly, on 1 Dec 2027", "You move to Home, paid monthly, on 1 Dec 2027", "We charge R99 on 1 Dec 2027"]));
