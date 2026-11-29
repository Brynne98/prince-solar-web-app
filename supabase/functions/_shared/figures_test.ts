// SOLAR-705 D3, D4: the one Saved and Independence formula the tiles and emails use (the SQL in
// plants.now_build is the same: journey test D3 checks it on the same numbers).
import { assertEquals } from "jsr:@std/assert@1";
import { enoughToCompare, independence, saved } from "./figures.ts";

Deno.test("saved: (home - imported) x rate, never below 0, no export income", () => {
  assertEquals(saved(3, 1, 2), 4);
  assertEquals(saved(1, 3, 2), 0);
});
Deno.test("independence: 1 - imported / home, 0 to 100, none until home is above 0", () => {
  assertEquals(Math.round(independence(3, 1)! * 10) / 10, 66.7);
  assertEquals(independence(0.6, 0.9), 0);
  assertEquals(independence(0, 0), null);
});
Deno.test("a period before counts with readings on 90% of it", () => {
  assertEquals(enoughToCompare(6, 7), false);
  assertEquals(enoughToCompare(28, 31), true);
  assertEquals(enoughToCompare(0, 0), false);
});
