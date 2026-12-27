// Sagar Garments – India Post webhook receiver (booking + tracking events).
// India Post calls: <supabase>/functions/v1/sg-ip-webhook?k=<secret>&t=booking|events
// No login (India Post cannot send one); the secret key in the link protects it.
import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "npm:@supabase/supabase-js@2";

const ok = (d: unknown = { ok: true }, status = 200) =>
  new Response(JSON.stringify(d), { status, headers: { "Content-Type": "application/json" } });
const BC = /^[A-Z]{2}\d{9}IN$/;
const clip = (s: unknown, n = 160) => String(s ?? "").replace(/\s+/g, " ").trim().slice(0, n);

function sameKey(a: string, b: string) {
  if (!a || !b || a.length !== b.length) return false;
  let x = 0;
  for (let i = 0; i < a.length; i++) x |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return x === 0;
}

// Find every object in the payload that names an India Post barcode.
function collect(node: any, out: any[] = [], depth = 0): any[] {
  if (!node || depth > 6) return out;
  if (Array.isArray(node)) { for (const n of node) collect(n, out, depth + 1); return out; }
  if (typeof node === "object") {
    const code = ["article_number", "barcode_no", "barcode", "article_no", "articleNumber", "awb", "tracking_id"]
      .map((k) => String(node[k] ?? "").toUpperCase().replace(/\s/g, "")).find((v) => BC.test(v));
    if (code) out.push({ code, o: node });
    for (const k of Object.keys(node)) if (node[k] && typeof node[k] === "object") collect(node[k], out, depth + 1);
  }
  return out;
}

Deno.serve(async (req) => {
  const u = new URL(req.url);
  const kind = (u.searchParams.get("t") || "events").slice(0, 20);
  const svc = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!);
  const { data: key } = await svc.rpc("sg_ip_webhook_secret");
  if (!sameKey(String(u.searchParams.get("k") || ""), String(key || ""))) return ok({ ok: false }, 401);
  if (req.method === "GET") return ok({ ok: true, ready: true });

  const raw = await req.text();
  let body: any = null;
  try { body = JSON.parse(raw); } catch { body = { raw: raw.slice(0, 20000) }; }
  await svc.rpc("sg_ip_webhook_save", { p_kind: kind, p_body: body });

  let updated = 0;
  try {
    for (const { code, o } of collect(body)) {
      const { data: ord } = await svc.from("sg_orders").select("id,status,ip_events").eq("tracking_id", code).maybeSingle();
      if (!ord) continue;
      const evCode = clip(o.event_code || o.eventCode || "", 40).toUpperCase();
      const ev = clip(o.event || o.event_description || o.event_name || o.status || o.del_status || evCode || (kind === "booking" ? "Booked at post office" : "Update"));
      const reason = clip(o.non_delivery_reason || o.nonDeliveryReason || o.reason || "", 120);
      const office = clip(o.office || o.office_name || o.event_office || "", 80);
      const when = clip([o.date || o.event_date || "", o.time || o.event_time || ""].join(" "), 40);
      const events = Array.isArray(ord.ip_events) ? ord.ip_events.slice(0, 39) : [];
      const item: any = { event: ev, office, date: when || new Date().toISOString(), via: "webhook", bc: code };
      // Return to sender (this scan, or an earlier one of the same barcode): it is coming back to the shop, never "Delivered".
      const isBack = (e: any) => e?.rts === true || e?.code === "ITEM_RETURN" || /return(ed|ing)?\s+to\s+sender|\brto\b|\brts\b/i.test(String(e?.event || ""));
      if (o.rts === true) item.rts = true;
      if (evCode) item.code = evCode;
      if (reason) item.reason = reason;
      const back = isBack(item) || events.some((e: any) => (!e?.bc || e.bc === code) && isBack(e));
      if (back) item.rts = true;
      events.unshift(item);
      const upd: any = { ip_events: events, ip_last_event: clip(ev + (reason ? " (" + reason + ")" : "") + (back ? " (return to shop)" : "") + (office ? " • " + office : "")), ip_last_event_at: new Date().toISOString() };
      // Use India Post's event code when it is sent (ITEM_DELIVERY = delivered); otherwise read the words.
      const isDelivered = evCode
        ? evCode === "ITEM_DELIVERY"
        : /deliver/i.test(ev) && !/not|non-?deliver|un-?deliver|attempt|fail|return/i.test(ev) && !reason;
      if (isDelivered && !back && ["Confirmed", "Accepted", "New Order", "Shipped"].includes(ord.status)) {
        upd.status = "Delivered";
        upd.delivered_at = new Date().toISOString();
      }
      await svc.from("sg_orders").update(upd).eq("id", ord.id);
      updated++;
    }
  } catch (e) {
    console.log("webhook update error:", String((e as any)?.message || e));
  }
  return ok({ ok: true, updated });
});
