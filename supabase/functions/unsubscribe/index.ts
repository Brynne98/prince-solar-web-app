// One-click unsubscribe for the List-Unsubscribe header (RFC 8058, SOLAR-158).
//
// The email's header carries https://…/functions/v1/unsubscribe?t=<token>&k=<kind>
// with List-Unsubscribe-Post: List-Unsubscribe=One-Click. Gmail and Apple Mail POST
// to it; no sign-in, the per-user token is the proof (email_unsub_token, 0091).
// A GET changes nothing, because mail scanners open links on their own; it sends
// the reader to the Notifications section instead. verify_jwt is off for this function.
// The app's unsubscribe.html (SOLAR-552) posts here from its button, so the answers
// can be read from that page (CORS).
import { serve } from "../_shared/errors.ts";
// the shared client: a statement timeout here is noted for the capacity watch too (SOLAR-870)
import { db } from "../_shared/db.ts";
const SETTINGS = "https://app.princesolarhub.co.za/?tab=account&section=notifications";
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

serve("unsubscribe", async (req) => {
  if (req.method === "GET") return Response.redirect(SETTINGS, 303);
  if (req.method !== "POST") return new Response(null, { status: 405, headers: { Allow: "GET, POST" } });
  const cors = { "Access-Control-Allow-Origin": "*" };

  const url = new URL(req.url);
  const token = url.searchParams.get("t") ?? "";
  const kind = url.searchParams.get("k") ?? "";
  if (!UUID.test(token)) return new Response("Not found", { status: 404, headers: cors });

  const { data, error } = await db.rpc("email_unsubscribe", { p_token: token, p_kind: kind });
  if (error) return new Response("Try again later", { status: 500, headers: cors });
  if (!data) return new Response("Not found", { status: 404, headers: cors });
  return new Response("Unsubscribed", { status: 200, headers: cors });
});
