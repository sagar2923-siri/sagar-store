// Sagar Garments – India Post (CEPT) helper. Admin only.
// Every call to India Post goes through Sagar's own server (fixed IP, whitelisted by India Post).
// actions: status, pincode, tariff, book, label, track
import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "npm:@supabase/supabase-js@2";

const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (d: unknown, status = 200) =>
  new Response(JSON.stringify(d), { status, headers: { ...CORS, "Content-Type": "application/json" } });

const UAT_BASE = "https://test.cept.gov.in/beextcustomer";
// Sandbox test data published in India Post's Customer Integrations approach document (not secret).
const UAT_LOGIN = { user: "9999999999", pass: "Dop@1234" };
const UAT_TEST = { customer: "3000064781", contract: "41585456", prefix: "ET", first: 21433001, last: 21434000 };
const SHOP = {
  name: "SAGAR GARMENTS",
  line1: "CTS NO.1814, KRISHIK SAMAJ COMPLEX",
  line2: "BELAGAVI",
  city: "BELAGAVI",
  state: "KARNATAKA",
  pin: "590003",
  mobile: "9740403332",
};

// ---------- small helpers ----------
const digits = (s: unknown) => String(s ?? "").replace(/\D/g, "");
const mobile10 = (s: unknown) => {
  const d = digits(s).slice(-10);
  return /^[6-9]\d{9}$/.test(d) ? d : "";
};
const clip = (s: unknown, n = 80) => String(s ?? "").replace(/\s+/g, " ").trim().slice(0, n);
// India Post: every filled text field must be 3–80 letters. Too short -> send blank (or a fallback).
const fld = (s: unknown, fallback = "") => { const v = clip(s); return v.length >= 3 ? v : fallback; };

// S10 (UPU) check digit for an 8-digit serial
function s10Check(serial8: string): number {
  const w = [8, 6, 4, 2, 3, 5, 9, 7];
  let sum = 0;
  for (let i = 0; i < 8; i++) sum += Number(serial8[i]) * w[i];
  let c = 11 - (sum % 11);
  if (c === 10) c = 0;
  if (c === 11) c = 5;
  return c;
}
function makeBarcode(prefix: string, serial: number): string {
  const s = String(serial).padStart(8, "0");
  return `${prefix.toUpperCase()}${s}${s10Check(s)}IN`;
}

function splitAddr(o: any): [string, string, string] {
  const full = clip([o.house_street, o.landmark].filter(Boolean).join(", ") || o.address || "", 240);
  const parts: string[] = [];
  let rest = full;
  while (rest && parts.length < 3) {
    if (rest.length <= 80) { parts.push(rest); break; }
    let cut = rest.lastIndexOf(" ", 80);
    if (cut < 40) cut = 80;
    parts.push(rest.slice(0, cut).trim());
    rest = rest.slice(cut).trim();
  }
  return [fld(parts[0], fld(o.city, "NEAR POST OFFICE")), fld(parts[1]), fld(parts[2])];
}

const BC_RE = /^[A-Z]{2}\d{9}IN$/;
// Orders that India Post news may move to Delivered (never a cancelled one).
const CAN_DELIVER = ["Confirmed", "Accepted", "New Order", "Shipped"];
// Return to sender: India Post marks these scans rts: true.
const isBack = (e: any) => e?.rts === true || /return(ed|ing)?\s+to\s+sender|\brto\b|\brts\b/i.test(String(e?.event || ""));

// Bulk tracking: older guide sends tracking_details as a list (event, office, date, time);
// approach document v1.13 sends an object { events: [ { timestamp, location, status } ] }. Read both.
function trackEvents(td: any): any[] {
  const list: any[] = Array.isArray(td) ? td : (Array.isArray(td?.events) ? td.events : (Array.isArray(td?.history) ? td.history : []));
  return list.filter((e: any) => e && typeof e === "object").map((e: any) => {
    const ts = String(e.timestamp || "");
    const out: any = { ...e };
    out.event = String(e.event ?? e.status ?? e.event_description ?? e.description ?? "");
    out.office = String(e.office ?? e.location ?? e.event_office_name ?? "");
    out.date = String(e.date ?? e.event_date ?? (ts ? ts.slice(0, 10) : ""));
    out.time = String(e.time ?? e.event_time ?? (ts.length > 11 ? ts.slice(11, 19) : ""));
    if (!out.code && e.event_code) out.code = String(e.event_code);
    if (!out.reason && e.non_delivery_reason) out.reason = String(e.non_delivery_reason);
    return out;
  });
}

// India Post product codes
const SERVICES: Record<string, { article: string; tariffPath: string; tariffCode: string; labelService: string }> = {
  SP: { article: "SP_INLAND_PARCEL", tariffPath: "/v1/speed-post/tariffs", tariffCode: "SP", labelService: "SP" },
  // Developer portal (TCD03) lists /v1/parcel-tariff/calculate; the older guide says business-parcel-tariff. We try both.
  BP: { article: "BUSINESS_PARCEL", tariffPath: "/v1/business-parcel-tariff/calculate", tariffCode: "BP", labelService: "BP" },
};

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  if (req.method !== "POST") return json({ ok: false, error: "POST only" }, 405);

  const url = Deno.env.get("SUPABASE_URL")!;
  const authHeader = req.headers.get("Authorization") || "";
  // Admin check: only the shop admin can read sg_admin_settings (RLS).
  const userClient = createClient(url, Deno.env.get("SUPABASE_ANON_KEY")!, { global: { headers: { Authorization: authHeader } } });
  const chk = await userClient.from("sg_admin_settings").select("id").limit(1);
  if (chk.error || !chk.data || !chk.data.length) return json({ ok: false, error: "Admin login required" }, 403);

  const svc = createClient(url, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!);
  let body: any = {};
  try { body = await req.json(); } catch { return json({ ok: false, error: "Bad request" }, 400); }

  const { data: setRow } = await svc.from("sg_admin_settings").select("*").eq("id", 1).maybeSingle();
  const cfg: any = (setRow && setRow.ip_cfg) || {};
  const base = String(cfg.env === "live" ? (cfg.live_base || "") : (cfg.uat_base || UAT_BASE)).replace(/\/$/, "");
  const sec = async (n: string) => ((await svc.rpc("sg_ip_secret", { p_name: n })).data as string) || "";
  const [ipUser, ipPass, proxyUrl] = await Promise.all([sec("ip_user"), sec("ip_pass"), sec("ip_proxy")]);
  // Sender mobile printed on India Post records (Setup), else the shop number.
  const senderMobile = mobile10(cfg.sender_mobile) || SHOP.mobile;

  // ---------- proxy client ----------
  let client: any = null;
  const closeClient = () => { try { client && client.close(); } catch { /* ignore */ } };
  const makeClient = () => {
    if (!proxyUrl) throw new Error("Server line (PROXY) not saved yet. Open India Post → Setup.");
    const u = new URL(String(proxyUrl).trim().replace(/^PROXY=/i, ""));
    const proxy: any = { url: `${u.protocol}//${u.hostname}:${u.port || 80}` };
    if (u.username) proxy.basicAuth = { username: decodeURIComponent(u.username), password: decodeURIComponent(u.password) };
    // @ts-ignore Deno API
    client = Deno.createHttpClient({ proxy });
  };
  const pfetch = async (target: string, init: RequestInit = {}, ms = 25000) => {
    if (!client) makeClient();
    const ctl = new AbortController();
    const t = setTimeout(() => ctl.abort(), ms);
    try {
      // @ts-ignore Deno fetch client option
      const r = await fetch(target, { ...init, client, signal: ctl.signal });
      // Read the reply inside the time limit too, so a half-sent answer cannot hang.
      const buf = await r.arrayBuffer();
      return new Response(buf.byteLength ? buf : null, { status: r.status, headers: r.headers });
    } finally { clearTimeout(t); }
  };

  // India Post error replies may hold objects or arrays; make them readable.
  const errText = (j: any, fallback: unknown) => {
    const v = j?.message ?? j?.error ?? j?.errors ?? j?.data ?? fallback;
    return typeof v === "string" ? v : JSON.stringify(v);
  };
  const tryLogin = async (username: string, password: string) => {
    const r = await pfetch(base + "/v1/access/login", {
      method: "POST",
      headers: { "Content-Type": "application/json", accept: "application/json" },
      body: JSON.stringify({ username, password }),
    });
    const text = await r.text();
    let j: any = {};
    try { j = JSON.parse(text); } catch { /* not json */ }
    const t = j?.data?.access_token;
    return { ok: r.ok && !!t, token: t || "", status: r.status, reason: clip(errText(j, text || r.status), 240) };
  };
  let token = "";
  const login = async () => {
    if (token) return token;
    if (!base) throw new Error("Live India Post address not set yet (Setup → Live).");
    if (cfg.env === "live" && (!ipUser || !ipPass)) throw new Error("India Post login not saved yet. Open India Post → Setup.");
    // Sandbox: India Post's test server only accepts the sample login from their approach document.
    const r = cfg.env === "live" ? await tryLogin(ipUser, ipPass) : await tryLogin(String(cfg.uat_user || UAT_LOGIN.user), String(cfg.uat_pass || UAT_LOGIN.pass));
    if (!r.ok) throw new Error("India Post login failed (HTTP " + r.status + "): " + r.reason);
    token = r.token;
    return token;
  };
  const api = async (path: string, init: RequestInit = {}) => {
    const t = await login();
    const headers: Record<string, string> = { accept: "application/json", Authorization: "Bearer " + t, ...(init.headers as any || {}) };
    return await pfetch(base + path, { ...init, headers });
  };
  const apiJson = async (path: string, init: RequestInit = {}) => {
    const r = await api(path, init);
    const text = await r.text();
    let j: any = null;
    try { j = JSON.parse(text); } catch { /* not json */ }
    return { status: r.status, ok: r.ok, j, text };
  };

  // Label API: approach document v1.13 and the portal say one object. The older guide sent a list, which also worked in UAT (25-12).
  const labelCall = async (label: any) => {
    const send = (b: unknown) => api("/v1/label/create/domestic", { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify(b) });
    const r = await send(label);
    if (r.status === 400 || r.status === 422) {
      const r2 = await send([label]);
      if (r2.ok) return r2;
    }
    return r;
  };

  const loadOrder = async (id: string) => {
    const { data } = await svc.from("sg_orders").select("*").eq("id", String(id || "")).maybeSingle();
    if (!data) throw new Error("Order not found");
    return data as any;
  };
  const officeId = Number(digits(cfg.office_id || setRow?.pickup_office_id)) || 0;
  // Sandbox (UAT) and Production use DIFFERENT Customer IDs. Never fall back from one to the other.
  //   UAT  -> ip_cfg.customer_id_uat  (India Post Sandbox ID)
  //   Live -> ip_cfg.customer_id      (India Post Profile / Production ID)
  const isLive = cfg.env === "live";
  const prodCustomerId = digits(cfg.customer_id);
  const customerId = isLive ? prodCustomerId : (digits(cfg.customer_id_uat) || UAT_TEST.customer);
  const contractFor = (svcKey: string) => !isLive ? (digits(cfg.contract_uat) || UAT_TEST.contract)
    : digits(svcKey === "BP" ? (cfg.contract_bp || "") : (cfg.contract_sp || setRow?.contract_id || ""));

  const tariff = async (destPin: string, weight: number, svcKey: string, l: number, b: number, h: number, codValue = 0) => {
    const s = SERVICES[svcKey] || SERVICES.SP;
    const q = new URLSearchParams({
      "product-code": s.tariffCode, weight: String(Math.round(weight)), "source-pincode": SHOP.pin,
      "destination-pincode": destPin, length: String(l), width: String(b), height: String(h),
    });
    if (svcKey === "BP") q.set("ins", "0"); else { q.set("INS", "0"); q.set("POD", "NO"); }
    if (codValue > 0) {
      if (svcKey === "BP") { q.set("cod", "true"); q.set("cod-amount", String(Math.round(codValue))); }
      else { q.set("COD", "TRUE"); q.set("CODVALUE", String(Math.round(codValue))); }
    }
    let r = await apiJson(s.tariffPath + "?" + q.toString());

    if (!r.ok || !r.j || r.j.success === false) throw new Error("Price check failed: " + clip(r.j?.message || r.text, 160));
    return r.j;
  };

  try {
    const action = String(body.action || "");

    if (action === "status") {
      const out: any = { ok: true, has_user: !!ipUser, has_pass: !!ipPass, has_proxy: !!proxyUrl, env: cfg.env === "live" ? "live" : "uat" };
      if (!proxyUrl) return json({ ...out, step: "proxy", message: "Server line (PROXY) not saved." });
      try {
        const r = await pfetch("https://api.ipify.org?format=json", {}, 12000);
        out.server_ip = (await r.json()).ip;
      } catch (e: any) {
        return json({ ...out, step: "proxy", message: "Cannot reach your server (" + clip(e?.message, 100) + "). Is it switched on?" });
      }
      if (isLive && (!ipUser || !ipPass)) return json({ ...out, step: "login", message: "India Post username/password not saved." });
      try {
        await login();
        out.login_ok = true;
        out.message = "Connected to India Post";
      } catch (e: any) {
        out.step = "indiapost";
        const em = String(e?.message || e);
        out.message = /abort|timed out/i.test(em)
          ? "India Post did not answer within 25 seconds. Press \"Check connection step by step\" to see where it stops."
          : /reset|refused|tls|handshake|connect/i.test(em)
          ? "India Post closed the connection from your server IP (IP not opened yet?)."
          : em;
        out.detail = clip(String(e?.message || e) + (e?.cause ? " | " + String(e.cause?.message || e.cause) : ""), 300);
        console.log("status login error:", out.detail);
      }
      return json(out);
    }

    // ---------- Step-by-step connection check (no login password sent, no order touched) ----------
    // For each India Post host: 1) our server opens a tunnel, 2) India Post answers the secure (TLS) handshake,
    // 3) India Post's web server replies to a plain request. Shows where it stops and how long each step took.
    if (action === "diag") {
      if (!proxyUrl) return json({ ok: false, error: "Server line (PROXY) not saved." });
      const pu = new URL(String(proxyUrl).trim().replace(/^PROXY=/i, ""));
      const auth = pu.username ? "Proxy-Authorization: Basic " + btoa(decodeURIComponent(pu.username) + ":" + decodeURIComponent(pu.password)) + "\r\n" : "";
      const enc = new TextEncoder(), dec = new TextDecoder();
      const within = <T>(p: Promise<T>, ms: number, what: string) => new Promise<T>((res, rej) => {
        const t = setTimeout(() => rej(new Error(what + ": no answer in " + Math.round(ms / 1000) + " s")), ms);
        p.then((v) => { clearTimeout(t); res(v); }, (e) => { clearTimeout(t); rej(e); });
      });
      const readHead = async (c: any, ms: number, what: string) => {
        let txt = "";
        const buf = new Uint8Array(4096);
        const end = Date.now() + ms;
        while (!txt.includes("\r\n\r\n") && txt.length < 8000) {
          const n = await within(c.read(buf), Math.max(1, end - Date.now()), what);
          if (n === null) break;
          txt += dec.decode(buf.subarray(0, n));
        }
        return txt;
      };
      const check = async (host: string, path: string, direct = false) => {
        const out: any = { host, direct, steps: [] };
        let conn: any = null;
        let t0 = Date.now();
        const add = (step: string, ok: boolean, info: string) => { out.steps.push({ step, ok, ms: Date.now() - t0, info: clip(info, 200) }); t0 = Date.now(); };
        try {
          if (direct) {
            // Straight from Supabase (not through our server): shows whether the host answers anyone at all.
            conn = await within(Deno.connect({ hostname: host, port: 443 }), 30000, "direct connect to " + host);
            add("tunnel", true, "TCP connection to " + host + ":443 opened (direct, " + String(conn.remoteAddr?.hostname || "") + ")");
          } else {
            conn = await within(Deno.connect({ hostname: pu.hostname, port: Number(pu.port || 80) }), 15000, "our server");
            await conn.write(enc.encode(`CONNECT ${host}:443 HTTP/1.1\r\nHost: ${host}:443\r\n${auth}\r\n`));
            const head = await readHead(conn, 60000, "tunnel to " + host);
            const line = head.split("\r\n")[0] || "(empty reply)";
            if (!/^HTTP\/1\.[01] 200/.test(line)) { add("tunnel", false, "our server said: " + line); return out; }
            add("tunnel", true, "TCP connection to " + host + ":443 opened");
          }
          // @ts-ignore Deno API
          conn = await within(Deno.startTls(conn, { hostname: host }), 60000, "secure handshake with " + host);
          add("tls", true, "secure (TLS) handshake done");
          await conn.write(enc.encode(`GET ${path} HTTP/1.1\r\nHost: ${host}\r\nUser-Agent: SagarGarments-check\r\nAccept: */*\r\nConnection: close\r\n\r\n`));
          const resp = await readHead(conn, 60000, "web reply from " + host);
          add("http", !!resp, (resp.split("\r\n")[0] || "(no reply)"));
        } catch (e: any) {
          add(out.steps.length === 0 ? "tunnel" : out.steps.length === 1 ? "tls" : "http", false, String(e?.message || e));
        } finally { try { conn && conn.close(); } catch { /* ignore */ } }
        return out;
      };
      let serverIp = "";
      try { const r = await pfetch("https://api.ipify.org?format=json", {}, 12000); serverIp = (await r.json()).ip; } catch (e: any) { serverIp = "error: " + clip(e?.message, 80); }
      // Public DNS answer for the Live host (IPv4 and IPv6), as Supabase sees it.
      const dns: any = {};
      for (const t of ["A", "AAAA"] as const) {
        // @ts-ignore Deno API
        try { dns[t] = await within(Deno.resolveDns("app.indiapost.gov.in", t), 10000, "DNS " + t); } catch (e: any) { dns[t] = "none (" + clip(e?.message, 60) + ")"; }
      }
      const results = await Promise.all([
        check("app.indiapost.gov.in", "/beextcustomer/v1/access/login"),
        check("app.indiapost.gov.in", "/beextcustomer/v1/access/login", true),
        check("test.cept.gov.in", "/beextcustomer/v1/access/login"),
        check("www.indiapost.gov.in", "/"),
      ]);
      console.log("diag " + JSON.stringify({ serverIp, dns, results }).slice(0, 4000));
      return json({ ok: true, server_ip: serverIp, dns, at: new Date().toISOString(), results });
    }

    // ---------- Sandbox self-test: runs every API once with a made-up parcel, touches no real order ----------
    // Results go to the function log and back to the admin, to send to CEPT as proof of UAT testing.
    if (action === "selftest") {
      if (isLive) return json({ ok: false, error: "Self-test runs only in Test (Sandbox) mode." });
      const steps: any[] = [];
      const step = (name: string, req: unknown, status: number, res: unknown) => {
        const row = { name, status, request: req, response: typeof res === "string" ? clip(res, 1500) : res };
        steps.push(row);
        console.log("selftest " + name + " HTTP " + status + ": " + JSON.stringify(row).slice(0, 3000));
      };
      try { await login(); step("login", { username: String(cfg.uat_user || UAT_LOGIN.user) }, 200, "token received"); }
      catch (e: any) { step("login", { username: String(cfg.uat_user || UAT_LOGIN.user) }, 0, String(e?.message || e)); return json({ ok: false, steps }); }
      const dest = digits(body.pincode).slice(0, 6) || "560001";
      // 1. Tariff (Business Parcel and Speed Post), 500 g
      for (const k of ["BP", "SP"]) {
        const sv = SERVICES[k];
        const q = new URLSearchParams({ "product-code": sv.tariffCode, weight: "500", "source-pincode": SHOP.pin, "destination-pincode": dest, length: "25", width: "20", height: "4" });
        if (k === "BP") q.set("ins", "0"); else { q.set("INS", "0"); q.set("POD", "NO"); }
        const path = sv.tariffPath + "?" + q.toString();
        const r = await apiJson(path);
        step("tariff_" + k, path, r.status, r.j ?? r.text);
      }
      // 2. Pincode search (drop-off office for Belagavi H.O 590001)
      const pr = await apiJson("/v1/pincode-search?pincode=590001&office-type=post");
      step("pincode_search", "/v1/pincode-search?pincode=590001&office-type=post", pr.status, pr.j ?? pr.text);
      const offs: any[] = Array.isArray(pr.j) ? pr.j : (Array.isArray(pr.j?.data) ? pr.j.data : []);
      const off = offs.find((x: any) => x.office_type_code === "HPO" || /\bH\.?O\b/i.test(String(x.office_name))) || offs[0];
      const dropOffice = Number(digits(off?.office_id)) || Number(digits(cfg.office_id)) || 0;
      // 3. Booking with India Post's test barcode series (one new barcode per run)
      const n = Math.min(UAT_TEST.last, Math.max(UAT_TEST.first, Number(cfg.uat_next) || UAT_TEST.first));
      await svc.from("sg_admin_settings").update({ ip_cfg: { ...cfg, uat_next: n + 1 } }).eq("id", 1);
      const barcode = makeBarcode(UAT_TEST.prefix, n);
      const article: any = {
        bulk_customer_id: customerId, contract_id: contractFor("BP"), barcode_no: barcode,
        pickup_or_dropoff: "DROPOFF", pickup_dropoff_office_id: dropOffice, article_type: "BUSINESS_PARCEL",
        physical_weight: 500, shape_of_article: "NROL", length: 25, breadth_diameter: 20, height: 4,
        priority_flag: "", delivery_instruction: "", delivery_slot: "", instruction_rts: "",
        sender_name: SHOP.name, sender_company: SHOP.name, sender_add_line_1: SHOP.line1, sender_add_line_2: SHOP.line2, sender_add_line_3: "",
        sender_city: SHOP.city, sender_state: SHOP.state, sender_pincode: SHOP.pin,
        sender_emailid: "", sender_alt_contact: "", sender_kyc: "", sender_tax_reference: "",
        receiver_name: "TEST CUSTOMER", receiver_company: "TEST CUSTOMER", receiver_add_line_1: "12 MG ROAD", receiver_add_line_2: "NEAR BUS STAND", receiver_add_line_3: "",
        receiver_city: "BENGALURU", receiver_state: "KARNATAKA", receiver_pincode: dest,
        receiver_emailid: "", receiver_alt_contact: "", receiver_kyc: "", receiver_tax_reference: "",
        alt_address_flag: "FALSE", pickup_address_flag: "FALSE", drop_off_pincode: "590001",
        sender_mobile_no: senderMobile, receiver_mobile_no: "9876543210",
        prepayment_code: "", value_of_prepayment: 0, codr_cod: "", value_for_codr_cod: "",
        insurance_type: "", value_of_insurance: 0, ack: "FALSE", reg: "FALSE", otp: "FALSE", bulk_reference: "UATTEST" + n,
      };
      const book = () => apiJson("/process-articles/" + customerId, { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify({ articles: [article] }) });
      let br = await book();
      if (!br.j?.valid_articles?.[0] && /article type must be/i.test(JSON.stringify(br.j || br.text))) { article.article_type = "BP"; br = await book(); }
      step("booking", { articles: [article] }, br.status, br.j ?? br.text);
      // 4. Label
      const now = new Date(Date.now() + 5.5 * 3600 * 1000);
      const p2 = (x: number) => String(x).padStart(2, "0");
      const label: any = {
        customer_id: Number(customerId), destination_pin: dest, delivery_office_name: "",
        booking_datetime: `${p2(now.getUTCDate())}-${p2(now.getUTCMonth() + 1)}-${now.getUTCFullYear()} ${p2(now.getUTCHours())}:${p2(now.getUTCMinutes())}:${p2(now.getUTCSeconds())}`,
        channel_type: "E", user_type: "R", user_id: Number(customerId), barcode_no: barcode, service_type: "BP", booking_type: "COMMERCIAL",
        article_length: "25", article_breadth: "20", article_height: "4", charged_weight: 500, physical_weight: 500, volumetric_weight: 400,
        insurance_flag: false, insurance_value: 0, recipient_name: "TEST CUSTOMER", recipient_mobile: "9876543210",
        recipient_addressl1: "12 MG ROAD", recipient_addressl2: "NEAR BUS STAND", recipient_addressl3: "", recipient_city: "BENGALURU", recipient_pin: dest, recipient_state: "KARNATAKA",
        sender_name: SHOP.name, sender_mobile: senderMobile, sender_addressl1: SHOP.line1, sender_addressl2: SHOP.line2, sender_addressl3: "",
        sender_city: SHOP.city, sender_pin: SHOP.pin, sender_state: SHOP.state, transmission_mode: "S", payment_mode: "CO",
        booking_office_name: "Belagavi H.O", booking_office_pin: "590001", size: "A6", total_amount: 0, payment_status: "PC",
        value_added_services: "", identifier: "Domestic", bkg_ref_id: "UATTEST" + n, priority: false, registered_flag: false,
      };
      const lr = await labelCall(label);
      const lbuf = new Uint8Array(await lr.arrayBuffer());
      const lpdf = lbuf.length > 4 && lbuf[0] === 0x25 && lbuf[1] === 0x50 && lbuf[2] === 0x44;
      step("label", { barcode_no: barcode }, lr.status, lpdf ? "PDF received (" + lbuf.length + " bytes)" : new TextDecoder().decode(lbuf.slice(0, 1500)));
      // 5. Tracking
      const tr = await apiJson("/v1/tracking/bulk", { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify({ bulk: [barcode] }) });
      step("tracking", { bulk: [barcode] }, tr.status, tr.j ?? tr.text);
      return json({ ok: true, barcode, steps });
    }

    if (action === "pincode") {
      const pin = digits(body.pincode).slice(0, 6);
      if (pin.length !== 6) return json({ ok: false, error: "Enter 6-digit pincode" });
      const r = await apiJson("/v1/pincode-search?pincode=" + pin + "&office-type=post");
      const list = Array.isArray(r.j) ? r.j : (Array.isArray(r.j?.data) ? r.j.data : []);
      if (!list.length) return json({ ok: false, error: "Pincode not found / no delivery" });
      const deliv = list.find((x: any) => x.delivery_office_flag === true && x.office_type_code !== "BPO");
      if (!deliv) return json({ ok: false, error: "No eligible delivery post office found for this pincode." });
      return json({ ok: true, office: deliv, count: list.length, city: deliv.city_name, state: deliv.state_name });
    }

    if (action === "tariff") {
      let pin = digits(body.pincode).slice(0, 6);
      let cod = 0;
      if (body.order_id) { const o = await loadOrder(body.order_id); pin = digits(o.pincode).slice(0, 6); if (o.payment_method === "COD") cod = Number(o.total_amount) || 0; }
      if (pin.length !== 6) return json({ ok: false, error: "Customer pincode is wrong" });
      const t = await tariff(pin, Number(body.weight) || 500, String(body.service || cfg.default_service || "BP") === "SP" ? "SP" : "BP", Number(body.l) || 25, Number(body.b) || 20, Number(body.h) || 4, cod);
      return json({ ok: true, amount: t.final_amount ?? t.total_amount ?? null, base: t.base_tariff, tax: t.total_tax, distance: t.distance_km, raw: t });
    }

    // ---------- India Post portal Excel (bulk upload) ----------
    // Gives the order a barcode from Sagar's allotted series (same counter as API booking, so a number is never used twice)
    // and marks the order as "in the Excel list". API booking then refuses this order, so it cannot be booked two times.
    if (action === "excel_add") {
      const o = await loadOrder(body.order_id);
      if (o.status === "Cancelled" || o.status === "Expired") return json({ ok: false, error: "This order is cancelled." });
      if (o.tracking_id) return json({ ok: false, error: "This order already has tracking number " + o.tracking_id + "." });
      if (o.ip_booked_at) return json({ ok: false, error: "This order is already booked with India Post." });
      if (o.payment_method !== "COD" && !o.payment_verified) return json({ ok: false, error: "Payment not received yet. Confirm payment first." });
      const weight = Math.round(Number(body.weight) || 0), l = Math.round(Number(body.l) || 0), b = Math.round(Number(body.b) || 0), h = Math.round(Number(body.h) || 0);
      if (!(weight >= 1 && weight <= 35000 && l >= 14 && l <= 150 && b >= 9 && b <= 150 && h >= 1 && h <= 150)) return json({ ok: false, error: "Enter the real packed weight and size first." });
      let barcode = String(o.ip_try_barcode || "").toUpperCase().replace(/\s/g, "");
      if (!barcode) {
        const isCodX = o.payment_method === "COD";
        const codPrefix = String(cfg.cod_series_prefix || "").toUpperCase();
        const useCod = isCodX && /^[A-Z]{2}$/.test(codPrefix);
        const prefix = useCod ? codPrefix : String(cfg.series_prefix || "").toUpperCase();
        if (!/^[A-Z]{2}$/.test(prefix)) return json({ ok: false, error: "Barcode series is not saved in Setup." });
        const { data: serial, error: se } = useCod ? await svc.rpc("sg_ip_take_serial_kind", { p_kind: "cod" }) : await svc.rpc("sg_ip_take_serial");
        if (se) return json({ ok: false, error: "Barcode error: " + se.message });
        if (serial === null || Number(serial) < 0) return json({ ok: false, error: "Barcode series is finished or missing. Ask India Post for new barcodes and save them in Setup." });
        barcode = makeBarcode(prefix, Number(serial));
        const t = await svc.from("sg_orders").update({ ip_try_barcode: barcode }).eq("id", o.id).is("ip_try_barcode", null).is("ip_booked_at", null).select("id");
        if (t.error || !t.data?.length) return json({ ok: false, error: "This order changed on another phone. Close and open it again." });
      }
      const u = await svc.from("sg_orders").update({ ip_mode: "EXCEL", total_weight_g: weight, ip_weight_g: weight, dim_l: l, dim_b: b, dim_h: h,
        ip_last_event: "In India Post Excel list (not uploaded yet)", ip_last_event_at: new Date().toISOString() }).eq("id", o.id).select("id");
      if (u.error || !u.data?.length) return json({ ok: false, error: "Could not save: " + (u.error?.message || "order not found") });
      return json({ ok: true, barcode });
    }
    if (action === "excel_remove") {
      // The barcode stays with this order (never given to another order); only the Excel mark is removed.
      const o = await loadOrder(body.order_id);
      if (o.ip_mode !== "EXCEL" || o.tracking_id) return json({ ok: false, error: "This order is not in the Excel list." });
      const u = await svc.from("sg_orders").update({ ip_mode: null, ip_last_event: null, ip_last_event_at: null }).eq("id", o.id).eq("ip_mode", "EXCEL").select("id");
      if (u.error || !u.data?.length) return json({ ok: false, error: "Could not remove: " + (u.error?.message || "changed") });
      return json({ ok: true });
    }

    if (action === "book") {
      const o = await loadOrder(body.order_id);
      if (o.status === "Cancelled" || o.status === "Expired") return json({ ok: false, error: "This order is cancelled." });
      if (o.tracking_id && o.ip_booked_at) return json({ ok: true, already: true, barcode: o.tracking_id });
      if (o.tracking_id) return json({ ok: false, error: "This order already has tracking number " + o.tracking_id + "." });
      if (o.ip_mode === "EXCEL") return json({ ok: false, error: "This order is in the India Post Excel list (barcode " + (o.ip_try_barcode || "-") + "). Upload that Excel in the India Post portal, or first press 'Remove from Excel list'." });
      if (o.status === "Shipped" || o.status === "Delivered") return json({ ok: false, error: "This order is already " + o.status.toLowerCase() + "." });
      if (o.payment_method !== "COD" && !o.payment_verified) return json({ ok: false, error: "Payment not received yet. Confirm payment first." });
      const svcKey = String(body.service || cfg.default_service || "BP") === "SP" ? "SP" : "BP";
      const weight = Math.max(1, Math.round(Number(body.weight) || 500));
      const articleType = svcKey === "SP" ? (weight <= 500 ? "SP_INLAND_DOC" : "SP_INLAND_PARCEL") : "BUSINESS_PARCEL";
      const l = Math.round(Number(body.l) || 25);
      const b = Math.round(Number(body.b) || 20);
      const h = Math.round(Number(body.h) || (articleType === "SP_INLAND_DOC" ? 2 : 4));
      const limits = articleType === "SP_INLAND_DOC" ? { minL: 1, maxL: 42, minB: 1, maxB: 29, minH: 1, maxH: 2, maxW: 500 } : { minL: 14, maxL: 150, minB: 9, maxB: 150, minH: 1, maxH: 150, maxW: 35000 };
      if (weight > limits.maxW || l < limits.minL || l > limits.maxL || b < limits.minB || b > limits.maxB || h < limits.minH || h > limits.maxH) return json({ ok: false, error: articleType + " dimensions/weight are outside India Post limits." });
      let dropOffice = officeId;
      if (String(dropOffice).length !== 8) {
        // Sagar hands parcels in at Belagavi H.O (590001).
        const offPin = digits(cfg.office_pin) || "590001";
        const r0 = await apiJson("/v1/pincode-search?pincode=" + offPin + "&office-type=post");
        const offs: any[] = Array.isArray(r0.j) ? r0.j : (Array.isArray(r0.j?.data) ? r0.j.data : []);
        const pick = offs.find((x: any) => x.office_type_code === "HPO" || /\bH\.?O\b/i.test(String(x.office_name)))
          || offs.find((x: any) => x.delivery_office_flag && x.office_type_code !== "BPO");
        dropOffice = Number(digits(pick?.office_id)) || 0;
        if (String(dropOffice).length !== 8) return json({ ok: false, error: "Drop-off post office ID missing. Enter it in Setup (8 digits), or subscribe to 'PIN Code Search' in the India Post developer portal." });
        await svc.from("sg_admin_settings").update({ ip_cfg: { ...cfg, office_id: String(dropOffice), office_name: cfg.office_name || clip(pick?.office_name), office_pin: offPin } }).eq("id", 1);
      }
      if (!customerId || customerId.length !== 10) return json({ ok: false, error: (isLive ? "Production" : "Sandbox") + " Customer ID missing in Setup (10 digits)." });
      if (!isLive && prodCustomerId && customerId === prodCustomerId) return json({ ok: false, error: "Sandbox is using the Production Customer ID. Set the Sandbox Customer ID." });
      const contract = contractFor(svcKey);
      if (!contract || contract.length !== 8) return json({ ok: false, error: (svcKey === "BP" ? "India Post Parcel" : "Speed Post") + " Contract ID missing in Setup (8 digits)." });
      const recvMobile = mobile10(o.phone);
      if (!recvMobile) return json({ ok: false, error: "Customer mobile number is not valid." });
      const pin = digits(o.pincode).slice(0, 6);
      if (pin.length !== 6) return json({ ok: false, error: "Customer pincode is wrong." });
      const isCod = o.payment_method === "COD";
      // Handover: DROPOFF (shop takes parcel to post office) or PICKUP (India Post collects from shop).
      const mode = String(body.mode || "DROPOFF").toUpperCase() === "PICKUP" ? "PICKUP" : "DROPOFF";
      let pickupDate = "", pickupSlot = "";
      if (mode === "PICKUP") {
        pickupSlot = String(body.pickup_slot || "");
        if (!["10:00-13:00", "13:00-16:00"].includes(pickupSlot)) return json({ ok: false, error: "Choose a pickup time (10–1 or 1–4)." });
        const m = /^(\d{4})-(\d{2})-(\d{2})$/.exec(String(body.pickup_date || ""));
        if (!m) return json({ ok: false, error: "Choose a pickup date." });
        const todayIst = new Date(Date.now() + 5.5 * 3600 * 1000).toISOString().slice(0, 10);
        if (String(body.pickup_date) < todayIst) return json({ ok: false, error: "Pickup date is in the past." });
        // India Post format: MM/DD/YYYY HH:MM:SS AM/PM (start of the slot)
        pickupDate = `${m[2]}/${m[3]}/${m[1]} ${pickupSlot.startsWith("10") ? "10:00:00 AM" : "01:00:00 PM"}`;
      }
      if (isCod && !(Number(o.total_amount) > 0)) return json({ ok: false, error: "COD amount is missing on this order." });

      // India Post requires a unique barcode from the allotted customer series.
      // COD parcels use the COD series (prefix EZ) when one is saved in Setup; otherwise the main series.
      // One order keeps ONE barcode until India Post clearly answers, so pressing Book again can never book it twice.
      const noAnswer = "India Post did not answer clearly. The parcel may already be booked. Wait 1 minute, then press Book again: the same barcode is used, so it cannot be booked twice.";
      const saveBooked = async (bc: string, tariffAmt: unknown) => {
        const upd: any = {
          tracking_id: bc, ip_service: svcKey, ip_weight_g: weight,
          ip_tariff: tariffAmt, ip_booked_at: new Date().toISOString(),
          ip_last_event: "Booked (data sent to India Post)", ip_last_event_at: new Date().toISOString(),
          ip_try_barcode: null, dim_l: l, dim_b: b, dim_h: h,
          ip_mode: mode, ip_pickup: mode === "PICKUP" ? `${body.pickup_date} ${pickupSlot}` : null,
        };
        const u = await svc.from("sg_orders").update(upd).eq("id", o.id).is("ip_booked_at", null);
        if (u.error) return json({ ok: false, uncertain: true, barcode: bc, error: "Booked with India Post (" + bc + ") but could not save: " + u.error.message + ". Press Book again: it will not be booked twice." });
        return json({ ok: true, barcode: bc, tariff: tariffAmt });
      };
      // Is this barcode already in India Post's system for this customer's PIN?
      const findBooked = async (bc: string) => {
        try {
          const t = await apiJson("/v1/tracking/bulk", { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify({ bulk: [bc] }) });
          const d = (Array.isArray(t.j?.data) ? t.j.data : []).map((x: any) => x?.booking_details || {})
            .find((x: any) => String(x.article_number || "").toUpperCase() === bc && digits(x.destination_pincode) === pin);
          return d || null;
        } catch { return null; }
      };
      let barcode = String(o.ip_try_barcode || "").toUpperCase().replace(/\s/g, "");
      let fresh = false;
      // The owner looked in the India Post portal and answered (only for the exact barcode that was asked about).
      if (body.confirm_booked || body.new_barcode) {
        if (!barcode || String(body.confirm_booked || body.new_barcode) !== barcode) return json({ ok: false, error: "This order changed. Close and open it again." });
        if (body.confirm_booked) return await saveBooked(barcode, null);
        const c = await svc.from("sg_orders").update({ ip_try_barcode: null }).eq("id", o.id).eq("ip_try_barcode", barcode).is("ip_booked_at", null).select("id");
        if (c.error || !c.data?.length) return json({ ok: false, error: "This order changed. Close and open it again." });
        barcode = "";
      }
      await login(); // no number is taken while India Post is not reachable
      const codPrefix = String(cfg.cod_series_prefix || "").toUpperCase();
      const useCodSeries = isCod && /^[A-Z]{2}$/.test(codPrefix);
      const prefix = useCodSeries ? codPrefix : String(cfg.series_prefix || "").toUpperCase();
      if (!barcode) {
        if (!/^[A-Z]{2}$/.test(prefix)) return json({ ok: false, error: "India Post allotted barcode prefix/range is not configured in Setup." });
        const { data: serial, error: se } = useCodSeries
          ? await svc.rpc("sg_ip_take_serial_kind", { p_kind: "cod" })
          : await svc.rpc("sg_ip_take_serial");
        if (se) return json({ ok: false, error: "Barcode error: " + se.message });
        if (serial === null || Number(serial) < 0) return json({ ok: false, error: "India Post allotted " + (useCodSeries ? "COD " : "") + "barcode range is missing or exhausted. Update the approved range in Setup." });
        barcode = makeBarcode(prefix, Number(serial));
        // Only one phone/laptop can claim the order; the other one must not send a second booking.
        const savedTry = await svc.from("sg_orders").update({ ip_try_barcode: barcode }).eq("id", o.id).is("ip_try_barcode", null).is("ip_booked_at", null).select("id");
        if (savedTry.error) return json({ ok: false, error: "Could not save reserved barcode: " + savedTry.error.message });
        if (!savedTry.data?.length) return json({ ok: false, error: "This order is being booked on another phone or tab. Wait 1 minute and check it again." });
        fresh = true;
      }
      if (!/^[A-Z]{2}\d{9}IN$/.test(barcode)) return json({ ok: false, error: "Barcode format is invalid." });

      const [a1, a2, a3] = splitAddr(o);
      const article: any = {
        bulk_customer_id: customerId,
        contract_id: contract,
        barcode_no: barcode,
        pickup_or_dropoff: mode,
        pickup_dropoff_office_id: dropOffice,
        article_type: articleType,
        physical_weight: weight,
        shape_of_article: "NROL",
        length: l, breadth_diameter: b, height: h,
        priority_flag: "", delivery_instruction: "", delivery_slot: "", instruction_rts: "",
        sender_name: SHOP.name, sender_company: SHOP.name,
        sender_add_line_1: SHOP.line1, sender_add_line_2: SHOP.line2, sender_add_line_3: "",
        sender_city: SHOP.city, sender_state: SHOP.state, sender_pincode: SHOP.pin,
        sender_emailid: "", sender_alt_contact: "", sender_kyc: "", sender_tax_reference: "",
        receiver_name: fld(o.customer_name, "CUSTOMER"), receiver_company: fld(o.customer_name, "CUSTOMER"),
        receiver_add_line_1: a1, receiver_add_line_2: a2, receiver_add_line_3: a3,
        receiver_city: fld(o.city, "NA CITY"), receiver_state: fld(o.state, "NA STATE"), receiver_pincode: pin,
        receiver_emailid: "", receiver_alt_contact: "", receiver_kyc: "", receiver_tax_reference: "",
        alt_address_flag: "FALSE", pickup_address_flag: mode === "PICKUP" ? "TRUE" : "FALSE",
        drop_off_pincode: mode === "DROPOFF" ? (digits(cfg.office_pin) || "590001") : "",
        sender_mobile_no: senderMobile, receiver_mobile_no: recvMobile,
        prepayment_code: "", value_of_prepayment: 0,
        // COD: India Post collects this amount from the customer and pays it to the shop.
        codr_cod: isCod ? "COD" : "", value_for_codr_cod: isCod ? Math.round(Number(o.total_amount) * 100) / 100 : "",
        insurance_type: "", value_of_insurance: 0,
        ack: "FALSE", reg: "FALSE", otp: "FALSE",
        bulk_reference: clip(o.id, 50),
      };
      if (mode === "PICKUP") Object.assign(article, {
        pickup_addressee_name: SHOP.name, pickup_company_name: SHOP.name,
        pickup_address_line1: SHOP.line1, pickup_address_line2: SHOP.line2, pickup_address_line3: "",
        pickup_city: SHOP.city, pickup_state: SHOP.state, pickup_pincode: SHOP.pin,
        pickup_email_id: "", pickup_alt_contact_no: "", pickup_mobile_no: senderMobile,
        pickup_schedule_slot: pickupSlot, pickup_schedule_date: pickupDate,
      });
      // A single website order uses the documented JSON booking endpoint first.
      // The file endpoint is a fallback only if the JSON route/method/subscription is unavailable.
      const send = async () => {
        const payload = { articles: [article] };
        const jr = await apiJson("/process-articles/" + customerId, {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify(payload),
        });
        if (![403, 404, 405].includes(jr.status)) return jr;
        const fd = new FormData();
        fd.append("file", new Blob([JSON.stringify(payload)], { type: "application/json" }), "booking-" + clip(o.id, 40) + ".json");
        return await apiJson("/process-articles-file/" + customerId, { method: "POST", body: fd });
      };
      let r: any;
      try {
        r = await send();
        // The guide lists both "BUSINESS_PARCEL" and "BP" as article type. If the long name is refused, try the short one.
        if (!r.j?.valid_articles?.[0] && /article type must be/i.test(JSON.stringify(r.j || r.text))) {
          article.article_type = svcKey;
          r = await send();
        }
      } catch (e: any) {
        console.log("book no answer:", o.id, barcode, clip(e?.message, 200));
        return json({ ok: false, uncertain: true, barcode, error: noAnswer });
      }
      const valid = r.j?.valid_articles?.[0];
      if (!r.ok || !valid) {
        const errs = r.j?.error_articles?.[0]?.errors || r.j?.errors?.map((e: any) => e.msg) || [r.j?.message || r.text || ("HTTP " + r.status)];
        const msg = clip((Array.isArray(errs) ? errs.map((x: any) => typeof x === "string" ? x : JSON.stringify(x)).join("; ") : String(errs)), 300);
        if (/duplicate|already/i.test(msg)) {
          // A number taken a moment ago for this order was never sent before, so another parcel has it: use the next one.
          if (fresh) {
            await svc.from("sg_orders").update({ ip_try_barcode: null }).eq("id", o.id).eq("ip_try_barcode", barcode);
            return json({ ok: false, error: "Barcode " + barcode + " is already used by another parcel. Nothing was booked. Press Book again to use the next number." });
          }
          // Sent before without an answer: most likely our own first try went through. Never take a new number by ourselves.
          const found = await findBooked(barcode);
          if (found) return await saveBooked(barcode, found.tariff ?? null);
          return json({ ok: false, used: true, barcode, error: "India Post says barcode " + barcode + " is already used. This parcel may be booked already." });
        }
        // Server trouble or an unreadable reply does not tell us whether the parcel was booked.
        if (r.status >= 500 || (r.ok && !r.j?.error_articles?.length)) {
          console.log("book unclear:", o.id, barcode, r.status, msg);
          return json({ ok: false, uncertain: true, barcode, error: noAnswer });
        }
        // A number India Post does not accept at all should not be tried again.
        if (/barcode/i.test(msg) && /invalid|range|series|allot/i.test(msg)) {
          await svc.from("sg_orders").update({ ip_try_barcode: null }).eq("id", o.id).eq("ip_try_barcode", barcode);
        }
        return json({ ok: false, error: "India Post did not accept: " + msg });
      }
      // Barcode India Post gave back (field name differs between versions of the guide).
      const gotBc = String(valid.barcode_no || valid.barcode || valid.article_number || valid.article_no || barcode).toUpperCase().replace(/\s/g, "");
      if (!BC_RE.test(gotBc)) return json({ ok: false, uncertain: true, barcode, error: "India Post accepted the parcel but sent a wrong barcode. Reply: " + clip(JSON.stringify(valid), 250) });
      return await saveBooked(gotBc, valid.calculated_tariff ?? null);
    }

    if (action === "label") {
      const o = await loadOrder(body.order_id);
      if (!o.tracking_id) return json({ ok: false, error: "Book the parcel first." });
      if (!customerId) return json({ ok: false, error: (isLive ? "Production" : "Sandbox") + " Customer ID missing in Setup." });
      const svcKey = o.ip_service === "BP" ? "BP" : "SP";
      const [a1, a2, a3] = splitAddr(o);
      const isCod = o.payment_method === "COD";
      const now = new Date(Date.now() + 5.5 * 3600 * 1000);
      const p = (n: number) => String(n).padStart(2, "0");
      const bdt = `${p(now.getUTCDate())}-${p(now.getUTCMonth() + 1)}-${now.getUTCFullYear()} ${p(now.getUTCHours())}:${p(now.getUTCMinutes())}:${p(now.getUTCSeconds())}`;
      const w = Number(o.ip_weight_g || o.total_weight_g || 500);
      const label: any = {
        customer_id: Number(customerId),
        destination_pin: digits(o.pincode).slice(0, 6),
        delivery_office_name: clip((/(?:^|,\s*)Post:\s*([^,]+)/.exec(String(o.address || "")) || [])[1] || ""),
        booking_datetime: bdt,
        channel_type: "E", user_type: "R", user_id: Number(customerId),
        barcode_no: o.tracking_id,
        service_type: SERVICES[svcKey].labelService,
        booking_type: "COMMERCIAL",
        article_length: String(o.dim_l || 25), article_breadth: String(o.dim_b || 20), article_height: String(o.dim_h || 4),
        charged_weight: Math.max(w, Math.round(Number(o.dim_l || 25) * Number(o.dim_b || 20) * Number(o.dim_h || 4) / 5)), physical_weight: w,
        volumetric_weight: Math.round(Number(o.dim_l || 25) * Number(o.dim_b || 20) * Number(o.dim_h || 4) / 5),
        insurance_flag: false, insurance_value: 0,
        recipient_name: clip(o.customer_name), recipient_mobile: mobile10(o.phone),
        // Line 2 is required on the label: never send it empty.
        recipient_addressl1: a1, recipient_addressl2: a2 || fld(o.landmark) || fld(o.city, "NA"), recipient_addressl3: a3,
        recipient_city: clip(o.city), recipient_pin: digits(o.pincode).slice(0, 6), recipient_state: clip(o.state),
        sender_name: SHOP.name, sender_mobile: senderMobile,
        sender_addressl1: SHOP.line1, sender_addressl2: SHOP.line2, sender_addressl3: "",
        sender_city: SHOP.city, sender_pin: SHOP.pin, sender_state: SHOP.state,
        transmission_mode: "S", payment_mode: "CO",
        booking_office_name: clip(cfg.office_name || "Belagavi H.O"), booking_office_pin: digits(cfg.office_pin) || "590001",
        size: body.size === "A7" ? "A7" : "A6",
        // total_amount = postage paid (India Post sample); COD is marked in value_added_services.
        total_amount: Number(o.ip_tariff) || 0,
        payment_status: "PC",
        value_added_services: isCod ? "COD" : "",
        identifier: "Domestic",
        bkg_ref_id: clip(o.id, 40),
        priority: false, registered_flag: false,
      };
      // COD amount printed on India Post's label (whole rupees).
      if (isCod) { label.vpcod_type = "COD"; label.vpcod_value = Math.round(Number(o.total_amount) || 0); }
      const r = await labelCall(label);
      const ct = r.headers.get("content-type") || "";
      const buf = new Uint8Array(await r.arrayBuffer());
      const isPdf = buf.length > 4 && buf[0] === 0x25 && buf[1] === 0x50 && buf[2] === 0x44 && buf[3] === 0x46;
      if (r.ok && isPdf) {
        let bin = "";
        for (let i = 0; i < buf.length; i += 0x8000) bin += String.fromCharCode(...buf.subarray(i, i + 0x8000));
        return json({ ok: true, pdf_b64: btoa(bin) });
      }
      let msg = "";
      try { const j = JSON.parse(new TextDecoder().decode(buf)); msg = j.message || j.error || JSON.stringify(j).slice(0, 200); }
      catch { msg = ct + " HTTP " + r.status; }
      // Some servers return the PDF as base64 inside JSON
      try {
        const j = JSON.parse(new TextDecoder().decode(buf));
        const b64 = j?.data?.pdf || j?.data?.label || j?.pdf || j?.label;
        if (typeof b64 === "string" && b64.length > 100) return json({ ok: true, pdf_b64: b64.replace(/^data:application\/pdf;base64,/, "") });
      } catch { /* ignore */ }
      return json({ ok: false, error: "Label not ready from India Post: " + clip(msg, 200) });
    }

    if (action === "track") {
      let list: any[] = [];
      if (body.order_id) list = [await loadOrder(body.order_id)];
      else {
        // Every parcel still on the way: booked here, or barcode typed by hand. Other couriers and own delivery are left out.
        const q = await svc.from("sg_orders").select("id,tracking_id,status,delivery_mode").in("status", CAN_DELIVER).not("tracking_id", "is", null).order("created_at", { ascending: false }).limit(1000);
        if (q.error) return json({ ok: false, error: "Could not read orders: " + q.error.message });
        list = (q.data || []).filter((o: any) => o.delivery_mode !== "self" && o.delivery_mode !== "courier");
      }
      const codes = list.map((o) => String(o.tracking_id || "").toUpperCase()).filter((c) => /^[A-Z]{2}\d{9}IN$/.test(c));
      if (!codes.length) return json({ ok: true, updated: 0, delivered: 0 });
      // Developer Portal: bulk tracking takes up to 50 article numbers per request.
      const all: any[] = [];
      for (let i = 0; i < codes.length; i += 50) {
        const r = await apiJson("/v1/tracking/bulk", { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify({ bulk: codes.slice(i, i + 50) }) });
        if (!r.ok || !Array.isArray(r.j?.data)) return json({ ok: false, error: "Tracking failed: " + clip(r.j?.message || r.text, 160) });
        all.push(...r.j.data);
      }
      let updated = 0, delivered = 0;
      for (const item of all) {
        const code = String(item?.booking_details?.article_number || "").toUpperCase();
        const o = list.find((x) => String(x.tracking_id).toUpperCase() === code);
        if (!o) continue;
        const ev = trackEvents(item.tracking_details);
        ev.sort((a: any, b: any) => (String(b.date) + " " + String(b.time || "")).localeCompare(String(a.date) + " " + String(a.time || "")));
        const last = ev[0];
        if (!ev.length) continue; // no scans yet: keep what is saved
        // Coming back / given back to the shop is never "Delivered".
        const back = ev.some(isBack);
        const upd: any = { ip_events: ev.slice(0, 40).map((e: any) => ({ ...e, bc: code })) };
        if (last) { upd.ip_last_event = clip(`${last.event}${back ? " (return to shop)" : ""}${last.office ? " • " + last.office : ""}`, 160); upd.ip_last_event_at = last.date || null; }
        const isDelivered = !back && (!!item?.booking_details?.delivery_confirmed_on || /^delivered$/i.test(String(item?.del_status?.del_status || "")) || (last && /^item delivered|^delivered/i.test(String(last.event))));
        const s1 = await svc.from("sg_orders").update(upd).eq("id", o.id);
        if (s1.error) { console.log("track save error:", o.id, s1.error.message); continue; }
        if (isDelivered) {
          const s2 = await svc.from("sg_orders").update({ status: "Delivered" }).eq("id", o.id).in("status", CAN_DELIVER).select("id");
          if (s2.data?.length) delivered++;
        }
        updated++;
      }
      return json({ ok: true, updated, delivered, events: body.order_id ? trackEvents(all[0]?.tracking_details) : undefined });
    }

    return json({ ok: false, error: "Unknown action" }, 400);
  } catch (e: any) {
    const m = String(e?.message || e);
    const friendly = /abort/i.test(m) ? "India Post did not answer in time. Try again."
      : /reset|refused|handshake|tls|connect/i.test(m) ? "Cannot reach India Post from your server (IP approval pending?)."
      : m;
    return json({ ok: false, error: clip(friendly, 300) });
  } finally {
    closeClient();
  }
});
