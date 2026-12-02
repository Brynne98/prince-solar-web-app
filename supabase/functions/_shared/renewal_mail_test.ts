// The yearly renewal notice (SOLAR-755): it names what is charged on the billing date, so a
// change booked for that day is named, not the plan that ends then.
import { assertEquals } from "jsr:@std/assert@1";
import { mail, type MailInput } from "./text.ts";

const heads = (over: Record<string, unknown>) => {
  const m = mail({ key: "renewal_soon", state: { plan: "family", plan_name: "Family", interval: "year", next_plan: "family",
    next_plan_name: "Family", next_interval: "year", next_amount_minor: 199000, currency: "ZAR", locale: "en-ZA",
    time_zone: "Africa/Johannesburg", next_charge_at: "2027-12-01T08:00:00Z", period_end: "2027-12-01T08:00:00Z", plants: [], prices: [], ...over } } as unknown as MailInput)!;
  return [m.subject, m.title];
};

Deno.test("renewal notice: the same plan, yearly", () =>
  assertEquals(heads({}), ["Your yearly Family plan renews on 1 Dec 2027", "Family renews on 1 Dec 2027"]));
Deno.test("renewal notice: a smaller plan booked", () =>
  assertEquals(heads({ next_plan: "home", next_plan_name: "Home" }), ["You move to Home on 1 Dec 2027", "You move to Home on 1 Dec 2027"]));
Deno.test("renewal notice: monthly booked", () =>
  assertEquals(heads({ next_interval: "month" }), ["Family is paid monthly from 1 Dec 2027", "Family is paid monthly from 1 Dec 2027"]));
