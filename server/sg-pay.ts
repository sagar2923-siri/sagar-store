// Sagar Garments – Razorpay online payment.
// Actions (POST JSON): create {order_id}, verify {order_id, razorpay_payment_id, razorpay_signature}, test (admin),
// cancel {order_id, by?} (customer: only before the shop accepts and before shipping; owner: by "owner"), refund_retry {order_id} (owner),
// return_refund {return_id, restock} (owner): sends back only the money of one returned item.
// Cancelling an online-paid order before shipping refunds the full amount through Razorpay automatically.
// Razorpay webhook (payment.captured / order.paid / refund.*) is detected by the X-Razorpay-Signature header.
import { createClient } from "npm:@supabase/supabase-js@2.49.1";

const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type, x-supabase-api-version",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
  "Content-Type": "application/json",
};
const reply = (body: unknown, status = 200) => new Response(JSON.stringify(body), { status, headers: cors });

const enc = new TextEncoder();
async function hmacHex(secret: string, msg: string) {
  const key = await crypto.subtle.importKey("raw", enc.encode(secret), { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
  const sig = await crypto.subtle.sign("HMAC", key, enc.encode(msg));
  return Array.from(new Uint8Array(sig)).map((b) => b.toString(16).padStart(2, "0")).join("");
}
function safeEqual(a: string, b: string) {
  if (a.length !== b.length) return false;
  let r = 0;
  for (let i = 0; i < a.length; i++) r |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return r === 0;
}

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  if (req.method !== "POST") return reply({ ok: false, message: "POST required" }, 405);

  const url = Deno.env.get("SUPABASE_URL")!;
  const svc = createClient(url, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false, autoRefreshToken: false } });
  const secret = async (name: string) => ((await svc.rpc("sg_pay_secret", { p_name: name })).data as string | null) || "";
  const settings = async () => (await svc.from("sg_settings").select("rzp_key_id, online_pay_enabled, store_name").eq("id", 1).single()).data;

  // Marks an order paid only once: the update matches only while payment_verified is still false,
  // so repeated verify calls or duplicate webhooks never change it twice.
  // Late payment (order already Expired after the 6-minute hold): confirm again if stock is still there,
  // otherwise the order is cancelled as sold out and the full amount is refunded.
  async function markPaid(order: Record<string, unknown>, paymentId: string): Promise<string> {
    if (order.status === "Expired") {
      const { data: lp, error: le } = await svc.rpc("sg_late_paid_svc", { p_order_id: order.id, p_payment_id: paymentId });
      if (le) throw new Error("db update failed");
      if (lp?.result === "sold_out") { await doRefund(order.id as string, paymentId, Number(order.total_amount)); return "sold_out"; }
      return lp?.result === "confirmed" ? "paid" : "skip";
    }
    const upd: Record<string, unknown> = { payment_verified: true, rzp_payment_id: paymentId, utr_ref: paymentId };
    if (order.status === "Pending Payment" || order.status === "Awaiting Payment") {
      upd.status = "Confirmed";
      upd.reservation_expires_at = null;
    }
    const { error } = await svc.from("sg_orders").update(upd).eq("id", order.id as string).eq("payment_verified", false);
    if (error) throw new Error("db update failed");
    return "paid";
  }

  // Asks Razorpay directly whether the payment is real, belongs to this order, has the right amount in INR,
  // and is captured. An authorized (not yet captured) payment is captured here.
  async function checkPayment(keyId: string, keySecret: string, paymentId: string, rzpOrderId: string, amountPaise: number) {
    const auth = { Authorization: "Basic " + btoa(keyId + ":" + keySecret) };
    const r = await fetch("https://api.razorpay.com/v1/payments/" + encodeURIComponent(paymentId), { headers: auth });
    const p = await r.json().catch(() => ({}));
    if (!r.ok) return { ok: false, why: "lookup" };
    if (p.order_id !== rzpOrderId) return { ok: false, why: "order" };
    if (Number(p.amount) !== amountPaise) return { ok: false, why: "amount" };
    if (String(p.currency) !== "INR") return { ok: false, why: "currency" };
    if (p.status === "captured") return { ok: true };
    if (p.status === "authorized") {
      const c = await fetch("https://api.razorpay.com/v1/payments/" + encodeURIComponent(paymentId) + "/capture", {
        method: "POST", headers: { ...auth, "Content-Type": "application/json" }, body: JSON.stringify({ amount: amountPaise, currency: "INR" }),
      });
      const cj = await c.json().catch(() => ({}));
      if (c.ok && cj.status === "captured") return { ok: true };
      // Razorpay may have auto-captured it at the same moment: look again.
      const r2 = await fetch("https://api.razorpay.com/v1/payments/" + encodeURIComponent(paymentId), { headers: auth });
      const p2 = await r2.json().catch(() => ({}));
      if (r2.ok && p2.status === "captured" && p2.order_id === rzpOrderId && Number(p2.amount) === amountPaise) return { ok: true };
      return { ok: false, why: "capture" };
    }
    return { ok: false, why: "status:" + p.status };
  }

  // Remembers each webhook event id; returns false if this event was already handled.
  async function firstTimeEvent(eventId: string, event: string, rzpOrderId: string) {
    if (!eventId) return true;
    const { data, error } = await svc.rpc("sg_pay_event_seen", { p_event_id: eventId, p_event: event, p_rzp_order_id: rzpOrderId || "" });
    if (error) return true; // table not created yet: the guarded update below still prevents double processing
    return data === true;
  }

  // Records the refund result on the order.
  async function setRefund(orderId: string, status: string, refundId: string, note: string) {
    await svc.rpc("sg_set_refund_svc", { p_order_id: orderId, p_status: status, p_refund_id: refundId, p_note: note });
  }

  // Full refund through Razorpay. First looks for a refund that already exists for this payment
  // (for example an earlier try that timed out), so the money is never sent back twice.
  async function doRefund(orderId: string, paymentId: string, amount: number) {
    const keyId = (await settings())?.rzp_key_id || "";
    const keySecret = await secret("rzp_key_secret");
    if (!keyId || !keySecret) { await setRefund(orderId, "failed", "", "Razorpay keys missing"); return { status: "failed", message: "Razorpay keys missing" }; }
    const auth = { Authorization: "Basic " + btoa(keyId + ":" + keySecret) };
    const base = "https://api.razorpay.com/v1/payments/" + encodeURIComponent(paymentId);
    const ex = await fetch(base + "/refunds", { headers: auth });
    const exj = await ex.json().catch(() => ({}));
    const old = ex.ok && Array.isArray(exj.items) ? exj.items.find((x: Record<string, unknown>) => x.status !== "failed") : null;
    if (old) {
      const st = old.status === "processed" ? "processed" : "pending";
      await setRefund(orderId, st, String(old.id), "");
      return { status: st };
    }
    const r = await fetch(base + "/refund", {
      method: "POST", headers: { ...auth, "Content-Type": "application/json" },
      body: JSON.stringify({ amount: Math.round(amount * 100), speed: "normal", receipt: orderId, notes: { order_id: orderId } }),
    });
    const j = await r.json().catch(() => ({}));
    if (r.ok && j.id) {
      const st = j.status === "processed" ? "processed" : "pending";
      await setRefund(orderId, st, String(j.id), "");
      return { status: st };
    }
    const why = j?.error?.description || ("Razorpay said " + r.status);
    await setRefund(orderId, "failed", "", why);
    return { status: "failed", message: why };
  }

  // Refund of one returned item (part of the payment). An earlier try for the same return is looked up first,
  // and nothing is sent when Razorpay cannot be asked, so the money is never sent back twice.
  async function doReturnRefund(returnId: string, orderId: string, paymentId: string, amount: number) {
    const save = (status: string, refundId: string, note: string) =>
      svc.rpc("sg_return_refund_set_svc", { p_id: returnId, p_status: status, p_refund_id: refundId, p_note: note });
    const fail = async (why: string) => { await save("failed", "", why); return { status: "failed", message: why }; };
    const keyId = (await settings())?.rzp_key_id || "";
    const keySecret = await secret("rzp_key_secret");
    if (!keyId || !keySecret) return fail("Razorpay keys missing");
    const auth = { Authorization: "Basic " + btoa(keyId + ":" + keySecret) };
    const base = "https://api.razorpay.com/v1/payments/" + encodeURIComponent(paymentId);
    const ex = await fetch(base + "/refunds?count=100", { headers: auth });
    const exj = await ex.json().catch(() => ({}));
    if (!ex.ok || !Array.isArray(exj.items)) return fail("Could not reach Razorpay. Please try again.");
    let rf = exj.items.find((x: Record<string, any>) => x.status !== "failed" && x.notes?.return_id === returnId);
    if (!rf) {
      const r = await fetch(base + "/refund", {
        method: "POST", headers: { ...auth, "Content-Type": "application/json" },
        body: JSON.stringify({ amount: Math.round(amount * 100), speed: "normal", notes: { order_id: orderId, return_id: returnId } }),
      });
      rf = await r.json().catch(() => ({}));
      if (!r.ok || !rf.id) return fail(rf?.error?.description || ("Razorpay said " + r.status));
    }
    const st = rf.status === "processed" ? "processed" : "pending";
    await save(st, String(rf.id), "");
    return { status: st, message: "" };
  }

  try {
    const raw = await req.text();

    // ---------- Razorpay webhook ----------
    const whSig = req.headers.get("x-razorpay-signature");
    if (whSig) {
      const whSecret = await secret("rzp_webhook_secret");
      if (!whSecret) return reply({ ok: false }, 400);
      if (!safeEqual(await hmacHex(whSecret, raw), whSig)) return reply({ ok: false }, 400);
      const ev = JSON.parse(raw);
      if (ev.event === "payment.captured" || ev.event === "order.paid") {
        const pay = ev.payload?.payment?.entity || {};
        const rzpOrderId = pay.order_id || ev.payload?.order?.entity?.id;
        if (rzpOrderId && pay.id && pay.status === "captured" && String(pay.currency) === "INR") {
          if (await firstTimeEvent(req.headers.get("x-razorpay-event-id") || "", String(ev.event), rzpOrderId)) {
            const { data: o } = await svc.from("sg_orders").select("id,status,total_amount,payment_verified").eq("rzp_order_id", rzpOrderId).maybeSingle();
            if (o && !o.payment_verified && Number(pay.amount) === Math.round(Number(o.total_amount) * 100)) await markPaid(o, pay.id);
          }
        }
      }
      if (ev.event === "refund.processed" || ev.event === "refund.failed") {
        const rf = ev.payload?.refund?.entity || {};
        if (rf.id && rf.notes?.return_id) {
          await svc.from("sg_returns").update({ refund_status: ev.event === "refund.processed" ? "processed" : "failed", refund_id: rf.id })
            .eq("id", String(rf.notes.return_id)).eq("status", "Done");
        } else if (rf.id && rf.payment_id) {
          await svc.from("sg_orders").update({ refund_status: ev.event === "refund.processed" ? "processed" : "failed", refund_id: rf.id })
            .eq("rzp_payment_id", rf.payment_id).eq("status", "Cancelled");
        }
      }
      return reply({ ok: true });
    }

    const body = raw ? JSON.parse(raw) : {};
    const action = String(body.action || "");
    const authHeader = req.headers.get("Authorization") || "";
    const token = authHeader.startsWith("Bearer ") ? authHeader.slice(7) : "";

    // ---------- Admin: test keys ----------
    if (action === "test") {
      const userClient = createClient(url, Deno.env.get("SUPABASE_ANON_KEY")!, { global: { headers: { Authorization: authHeader } } });
      const chk = await userClient.from("sg_admin_settings").select("id").limit(1);
      if (chk.error || !chk.data || !chk.data.length) return reply({ ok: false, message: "Admin login required" }, 403);
      const s = await settings();
      const keySecret = await secret("rzp_key_secret");
      if (!s?.rzp_key_id || !keySecret) return reply({ ok: false, message: "Key ID or Key Secret missing" });
      const r = await fetch("https://api.razorpay.com/v1/orders?count=1", { headers: { Authorization: "Basic " + btoa(s.rzp_key_id + ":" + keySecret) } });
      if (r.ok) return reply({ ok: true, mode: s.rzp_key_id.startsWith("rzp_live_") ? "live" : "test" });
      const e = await r.json().catch(() => ({}));
      return reply({ ok: false, message: e?.error?.description || ("Razorpay said " + r.status) });
    }

    // ---------- Cancel order + automatic refund ----------
    if (action === "cancel" || action === "refund_retry") {
      if (!token) return reply({ ok: false, message: "Please login again with OTP." }, 401);
      const { data: cu } = await svc.auth.getUser(token);
      const cuser = cu?.user;
      if (!cuser) return reply({ ok: false, message: "Please login again with OTP." }, 401);
      const userClient = createClient(url, Deno.env.get("SUPABASE_ANON_KEY")!, { global: { headers: { Authorization: authHeader } } });
      const chk = await userClient.from("sg_admin_settings").select("id").limit(1);
      const isOwner = !chk.error && !!chk.data && chk.data.length > 0;
      const oid = String(body.order_id || "").toUpperCase();
      const { data: o } = await svc.from("sg_orders").select("id,auth_user_id,phone,status,total_amount,rzp_payment_id,refund_status").eq("id", oid).maybeSingle();
      const last10 = (v: unknown) => String(v || "").replace(/\D/g, "").slice(-10);
      const mine = !!o && (o.auth_user_id === cuser.id || (last10(o.phone) !== "" && last10(o.phone) === last10(cuser.phone)));
      if (!o || (!isOwner && !mine)) return reply({ ok: false, message: "Order not found." }, 404);
      let amount = Number(o.total_amount);
      let paymentId = String(o.rzp_payment_id || "");
      if (action === "cancel") {
        const by = isOwner && body.by === "owner" ? "owner" : "customer";
        const { data: c, error: ce } = await svc.rpc("sg_cancel_order_svc", { p_order_id: oid, p_by: by });
        if (ce || !c) return reply({ ok: false, message: "Could not cancel. Please try again." }, 500);
        if (!c.ok) return reply({ ok: false, message: c.message }, 409);
        amount = Number(c.amount);
        if (!c.refund_needed) return reply({ ok: true, cancelled: true, refund: c.manual_refund ? "manual" : (c.shipped ? "shipped" : "none"), amount });
        paymentId = String(c.payment_id || "");
      } else {
        if (!isOwner) return reply({ ok: false, message: "Admin login required" }, 403);
        if (o.status !== "Cancelled" || o.refund_status !== "failed" || !paymentId) return reply({ ok: false, message: "Nothing to retry." }, 409);
      }
      const rr = await doRefund(oid, paymentId, amount);
      return reply({ ok: true, cancelled: true, refund: rr.status, amount, message: rr.message || "" });
    }

    // ---------- Refund of one returned item ----------
    if (action === "return_refund") {
      if (!token) return reply({ ok: false, message: "Admin login required" }, 401);
      const userClient = createClient(url, Deno.env.get("SUPABASE_ANON_KEY")!, { global: { headers: { Authorization: authHeader } } });
      const chk = await userClient.from("sg_admin_settings").select("id").limit(1);
      if (chk.error || !chk.data || !chk.data.length) return reply({ ok: false, message: "Admin login required" }, 403);
      const rid = String(body.return_id || "").toUpperCase();
      const { data: b, error: be } = await svc.rpc("sg_return_refund_svc", { p_id: rid, p_restock: body.restock === true });
      if (be || !b) return reply({ ok: false, message: "Could not start the refund. Please try again." }, 500);
      if (!b.ok) return reply({ ok: false, message: b.message }, 409);
      const rr = await doReturnRefund(rid, String(b.order_id), String(b.payment_id), Number(b.amount));
      return reply({ ok: true, refund: rr.status, amount: Number(b.amount), message: rr.message });
    }

    // ---------- Customer: create / verify ----------
    if (!token) return reply({ ok: false, message: "Please verify your mobile number with OTP first." }, 401);
    const { data: u } = await svc.auth.getUser(token);
    const user = u?.user;
    if (!user) return reply({ ok: false, message: "Please login again with OTP." }, 401);

    const orderId = String(body.order_id || "").toUpperCase();
    const { data: order } = await svc.from("sg_orders")
      .select("id,status,total_amount,payment_method,payment_verified,rzp_order_id,auth_user_id,customer_name,phone")
      .eq("id", orderId).maybeSingle();
    if (!order || order.auth_user_id !== user.id || order.payment_method !== "ONLINE") return reply({ ok: false, message: "Order not found." }, 404);
    if (order.payment_verified) return reply({ ok: true, paid: true, order_id: order.id });

    const s = await settings();
    const keySecret = await secret("rzp_key_secret");
    if (!s?.online_pay_enabled || !s.rzp_key_id || !keySecret) return reply({ ok: false, message: "Online payment is not available right now." }, 400);

    if (action === "create") {
      if (order.status !== "Pending Payment" && order.status !== "Awaiting Payment") return reply({ ok: false, message: "This order has expired. Please order again." }, 409);
      let rzpOrderId = order.rzp_order_id as string | null;
      const amount = Math.round(Number(order.total_amount) * 100);
      if (!rzpOrderId) {
        const r = await fetch("https://api.razorpay.com/v1/orders", {
          method: "POST",
          headers: { "Content-Type": "application/json", Authorization: "Basic " + btoa(s.rzp_key_id + ":" + keySecret) },
          body: JSON.stringify({ amount, currency: "INR", receipt: order.id, notes: { order_id: order.id } }),
        });
        const j = await r.json().catch(() => ({}));
        if (!r.ok || !j.id) return reply({ ok: false, message: "Payment gateway error: " + (j?.error?.description || r.status) }, 502);
        rzpOrderId = j.id;
        await svc.from("sg_orders").update({ rzp_order_id: rzpOrderId }).eq("id", order.id);
      }
      return reply({ ok: true, key_id: s.rzp_key_id, rzp_order_id: rzpOrderId, amount, currency: "INR", name: s.store_name || "Sagar Garments", order_id: order.id });
    }

    if (action === "verify") {
      const pid = String(body.razorpay_payment_id || "");
      const sig = String(body.razorpay_signature || "");
      if (!order.rzp_order_id || !pid || !sig) return reply({ ok: false, message: "Payment details missing." }, 400);
      const expected = await hmacHex(keySecret, order.rzp_order_id + "|" + pid);
      if (!safeEqual(expected, sig)) return reply({ ok: false, message: "Payment could not be verified." }, 400);
      const chk = await checkPayment(s.rzp_key_id, keySecret, pid, order.rzp_order_id as string, Math.round(Number(order.total_amount) * 100));
      if (!chk.ok) return reply({ ok: false, message: "Payment is not complete yet. If money was deducted, it will be confirmed automatically." }, 400);
      let res = await markPaid(order, pid);
      if (res === "skip") {
        // the Razorpay webhook handled this late payment a moment earlier: report what it decided
        const { data: now } = await svc.from("sg_orders").select("status,cancelled_by").eq("id", order.id).maybeSingle();
        if (now?.status === "Cancelled" && now?.cancelled_by === "sold_out") res = "sold_out";
      }
      if (res === "sold_out") return reply({ ok: false, sold_out: true, order_id: order.id, message: "Sorry, this item sold out while you were paying. Your full money is being refunded (usually within 48 hours)." }, 409);
      return reply({ ok: true, paid: true, order_id: order.id, payment_id: pid });
    }

    return reply({ ok: false, message: "Unknown action" }, 400);
  } catch (_e) {
    return reply({ ok: false, message: "Unexpected payment error. Please try again." }, 500);
  }
});
