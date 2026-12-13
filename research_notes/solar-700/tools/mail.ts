import { plantEvent } from "/Users/brynneprince/.t3/worktrees/prince-solar-web-app/t3-solar-700-redesign-2-2275d83d3974f52a/supabase/functions/_shared/email.ts";
const m = plantEvent("My home", 1, "SunSynk", { kind: "grid_back", since: "14:32", at: "16:05", lasted: "1h 33m", chargePct: 41 } as any);
Deno.writeTextFileSync("/private/tmp/claude-501/-Users-brynneprince--t3-worktrees-prince-solar-web-app-t3-solar-700-redesign-2-2275d83d3974f52a/e32934a9-ea01-47fb-a0ab-496b31608a45/scratchpad/srv/_mail.html", m.html); console.log(m.subject);
