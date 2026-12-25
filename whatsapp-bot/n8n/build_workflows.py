#!/usr/bin/env python3
"""Builds the importable n8n workflow JSON files for the Sagar Garments WhatsApp bot.

Usage:  python3 build_workflows.py OUT_DIR [--test BASE]
  --test BASE  points Supabase/Anthropic/YCloud URLs at a local mock server (BASE, e.g. http://127.0.0.1:8787)
"""
import json, sys, uuid, pathlib

HERE = pathlib.Path(__file__).parent
OUT = pathlib.Path(sys.argv[1])
TEST = sys.argv[3] if len(sys.argv) > 3 and sys.argv[2] == "--test" else None
OUT.mkdir(parents=True, exist_ok=True)

SUPABASE_URL = TEST + "/supabase" if TEST else "https://gfvyasgyceysfprvxysj.supabase.co"
ANTHROPIC_URL = TEST + "/anthropic/v1/messages" if TEST else "https://api.anthropic.com/v1/messages"
YCLOUD_URL = TEST + "/ycloud/v2" if TEST else "https://api.ycloud.com/v2"
TELEGRAM_URL = TEST + "/telegram" if TEST else "https://api.telegram.org"
PUBLISHABLE_KEY = "sb_publishable_lIsXaKvZIyGmqApK1M7qgA_7hcX7vZU"   # public key (already in the website)
PAGE_URL = "https://sagargarments.in/whatsapp.html"

# Only one n8n credential: the bot token (install.sh writes it from SG_TOKEN).
# Claude / YCloud / Telegram keys are typed by the owner on the WhatsApp Leads page,
# stored in Supabase, and read by each run through the "Keys" step (rpc wa_bot_config).
CRED = {
    "bot":       {"id": "sgWaBotToken0001", "name": "SG Supabase Bot Token"},
}
KEY = "$('Keys').first().json"

SYSTEM_PROMPT = (HERE / "prompt_system.txt").read_text()
SCHEMA = json.loads((HERE / "ai_schema.json").read_text())

def nid(): return str(uuid.uuid4())

class WF:
    def __init__(self, name):
        self.name, self.nodes, self.conn = name, [], {}
    def add(self, name, type_, version, params, pos, **extra):
        n = {"parameters": params, "id": nid(), "name": name, "type": type_, "typeVersion": version, "position": pos}
        n.update(extra)
        self.nodes.append(n); return name
    def link(self, a, b, out=0, inp=0):
        c = self.conn.setdefault(a, {"main": []})["main"]
        while len(c) <= out: c.append([])
        c[out].append({"node": b, "type": "main", "index": inp})
    def dump(self, fname, tags):
        wf = {"name": self.name, "nodes": self.nodes, "connections": self.conn, "active": False,
              "settings": {"executionOrder": "v1", "timezone": "Asia/Kolkata", "saveManualExecutions": True,
                           "callerPolicy": "workflowsFromSameOwner"},
              "pinData": {}, "meta": {"templateCredsSetupCompleted": True},
              "tags": [], "id": tags}
        (OUT / fname).write_text(json.dumps(wf, ensure_ascii=False, indent=2))

def config_node(wf, pos):
    return wf.add("Config", "n8n-nodes-base.set", 3.4, {
        "mode": "manual",
        "assignments": {"assignments": [
            {"id": nid(), "name": "SUPABASE_URL", "value": SUPABASE_URL, "type": "string"},
            {"id": nid(), "name": "SUPABASE_PUBLISHABLE_KEY", "value": PUBLISHABLE_KEY, "type": "string"},
            {"id": nid(), "name": "ANTHROPIC_URL", "value": ANTHROPIC_URL, "type": "string"},
            {"id": nid(), "name": "AI_MODEL", "value": "claude-haiku-5-5", "type": "string"},
            {"id": nid(), "name": "YCLOUD_URL", "value": YCLOUD_URL, "type": "string"},
            {"id": nid(), "name": "TELEGRAM_URL", "value": TELEGRAM_URL, "type": "string"},
            {"id": nid(), "name": "PAGE_URL", "value": PAGE_URL, "type": "string"},
        ]},
        "includeOtherFields": True, "options": {}}, pos)

def rpc(wf, name, fn, body_expr, pos, on_error=None):
    params = {
        "method": "POST",
        "url": "={{ $('Config').first().json.SUPABASE_URL }}/rest/v1/rpc/" + fn,
        "authentication": "genericCredentialType", "genericAuthType": "httpHeaderAuth",
        "sendHeaders": True,
        "headerParameters": {"parameters": [
            {"name": "apikey", "value": "={{ $('Config').first().json.SUPABASE_PUBLISHABLE_KEY }}"},
            {"name": "Content-Type", "value": "application/json"}]},
        "sendBody": True, "specifyBody": "json", "jsonBody": body_expr,
        "options": {"timeout": 20000}}
    extra = {"credentials": {"httpHeaderAuth": CRED["bot"]}, "retryOnFail": True, "maxTries": 3, "waitBetweenTries": 2000}
    if on_error: extra["onError"] = on_error
    return wf.add(name, "n8n-nodes-base.httpRequest", 4.2, params, pos, **extra)

def keys_node(wf, pos):
    # reads the Claude / YCloud / Telegram keys saved on the owner page
    return rpc(wf, "Keys", "wa_bot_config", "={{ JSON.stringify({}) }}", pos)

def ycloud_headers():
    return {"sendHeaders": True, "headerParameters": {"parameters": [
        {"name": "X-API-Key", "value": "={{ " + KEY + ".ycloud_key }}"}]}}

def ycloud_send(wf, name, phone_from, phone_to, text, pos, image="$json.image_url", buttons="$json.buttons"):
    # with a website photo (jpg/png): one image message, the reply as its caption (max 1024 chars)
    # with tap options (and no photo): one interactive message with up to 3 reply buttons (body max 1024 chars)
    img_cond = "(" + image + " && String(" + text + ").length <= 1000)"
    btn_cond = "(Array.isArray(" + buttons + ") && " + buttons + ".length > 0 && String(" + text + ").length <= 1024)"
    btn_msg = ("{ type: 'interactive', interactive: { type: 'button', body: { text: String(" + text + ") }, action: { buttons: " +
               buttons + ".slice(0, 3).map((t, i) => ({ type: 'reply', reply: { id: 'b' + (i + 1), title: String(t).slice(0, 20) } })) } } }")
    return wf.add(name, "n8n-nodes-base.httpRequest", 4.2, {
        "method": "POST",
        "url": "={{ $('Config').first().json.YCLOUD_URL }}/whatsapp/messages/sendDirectly",
        **ycloud_headers(),
        "sendBody": True, "specifyBody": "json",
        "jsonBody": "={{ JSON.stringify(Object.assign({ from: '+' + " + phone_from + ", to: '+' + " + phone_to + " }, " +
                    img_cond + " ? { type: 'image', image: { link: " + image + ", caption: " + text + " } } : " +
                    btn_cond + " ? " + btn_msg +
                    " : { type: 'text', text: { body: " + text + " } })) }}",
        "options": {"timeout": 20000}}, pos, onError="continueRegularOutput")

def code(wf, name, js, pos, mode=None):
    p = {"jsCode": js}
    if mode: p["mode"] = mode
    return wf.add(name, "n8n-nodes-base.code", 2, p, pos)

def tg_call(wf, name, method, body_js, pos):
    # Telegram Bot API over plain HTTP (token from the Keys step)
    return wf.add(name, "n8n-nodes-base.httpRequest", 4.2, {
        "method": "POST",
        "url": "={{ $('Config').first().json.TELEGRAM_URL }}/bot{{ " + KEY + ".telegram_token }}/" + method,
        "sendBody": True, "specifyBody": "json", "jsonBody": "={{ JSON.stringify(" + body_js + ") }}",
        "options": {"timeout": 20000}}, pos, onError="continueRegularOutput")

def tg_send(wf, name, pos, buttons=False):
    kb = ""
    if buttons:
        kb = (", reply_markup: { inline_keyboard: ["
              "[{ text: '✅ Send', callback_data: 'send:' + $json.draft_id }, { text: '✖️ Skip', callback_data: 'skip:' + $json.draft_id }],"
              "[{ text: '📱 Open in WhatsApp', url: $json.wa_link }]] }")
    return tg_call(wf, name, "sendMessage",
                   "{ chat_id: $json.chat_id, text: $json.text, parse_mode: 'HTML', disable_web_page_preview: true" + kb + " }", pos)

def if_true(wf, name, expr, pos):
    return wf.add(name, "n8n-nodes-base.if", 2.2, {
        "conditions": {"options": {"caseSensitive": True, "leftValue": "", "typeValidation": "loose", "version": 2},
                       "conditions": [{"id": nid(), "leftValue": expr, "rightValue": "",
                                       "operator": {"type": "boolean", "operation": "true", "singleValue": True}}],
                       "combinator": "and"},
        "looseTypeValidation": True, "options": {}}, pos)

def switch(wf, name, expr, keys, pos):
    rules = []
    for k in keys:
        rules.append({"conditions": {"options": {"caseSensitive": True, "leftValue": "", "typeValidation": "loose", "version": 2},
                                     "conditions": [{"id": nid(), "leftValue": expr, "rightValue": k,
                                                     "operator": {"type": "string", "operation": "equals"}}],
                                     "combinator": "and"},
                      "renameOutput": True, "outputKey": k})
    return wf.add(name, "n8n-nodes-base.switch", 3.2, {"rules": {"values": rules}, "looseTypeValidation": True, "options": {}}, pos)

# ----------------------------------------------------------------------------------
# Shared JS snippets
# ----------------------------------------------------------------------------------
JS_ESC = r"""
const esc = (s) => String(s ?? '').replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');
const fmtPhone = (p) => { p = String(p || ''); return p.length === 12 && p.startsWith('91') ? '+91 ' + p.slice(2, 7) + ' ' + p.slice(7) : '+' + p; };
"""

# ==================================================================================
# Workflow 1: inbound WhatsApp messages
# ==================================================================================
w = WF("SG WhatsApp 1 - Customer messages")
w.add("YCloud Webhook", "n8n-nodes-base.webhook", 2, {
    "httpMethod": "POST", "path": "sg-whatsapp-in", "responseMode": "onReceived",
    "options": {"rawBody": True, "responseCode": 200}}, [0, 300], webhookId=nid())
config_node(w, [220, 300])
keys_node(w, [990, 460])
code(w, "Pack Raw Body", r"""
// Exact raw body + signature header -> Supabase verifies the YCloud signature.
const item = $input.first();
const hook = $('YCloud Webhook').first();
let raw = '';
if (hook.binary && hook.binary.data) {
  raw = (await this.helpers.getBinaryDataBuffer(0, 'data')).toString('utf8');
} else {
  raw = JSON.stringify(hook.json.body ?? {});
}
const h = hook.json.headers || {};
return [{ json: { p_raw: raw, p_sig: String(h['ycloud-signature'] || '') } }];
""", [440, 300])
rpc(w, "Save Message", "wa_webhook", "={{ JSON.stringify({ p_raw: $json.p_raw, p_sig: $json.p_sig }) }}", [660, 300])
code(w, "Customer Message?", r"""
const r = $input.first().json;
if (!r || r.skip || !r.message_id) return [];   // owner echo, duplicate, status update, bad signature
return [{ json: r }];
""", [880, 300])
w.add("Wait 45s (customer may send more)", "n8n-nodes-base.wait", 1.1, {"amount": 45}, [1100, 300], webhookId=nid())
rpc(w, "Prepare Chat", "wa_prepare", "={{ JSON.stringify({ p_message_id: $('Customer Message?').first().json.message_id }) }}", [1320, 300])
code(w, "Latest Message?", r"""
const r = $input.first().json;
if (!r || r.skip) return [];   // a newer message arrived; that run will handle all of them
return [{ json: r }];
""", [1540, 300])
if_true(w, "Has Photos?", "={{ ($json.images || []).length > 0 }}", [1760, 300])
code(w, "One Item Per Photo", "return ($input.first().json.images || []).map(i => ({ json: i }));", [1980, 160])
w.add("Download Photo", "n8n-nodes-base.httpRequest", 4.2, {
    "url": "={{ $json.url }}",
    **ycloud_headers(),
    "options": {"timeout": 30000, "response": {"response": {"responseFormat": "file"}}}}, [2200, 160],
    onError="continueRegularOutput")

build_js = r"""
// Builds the Claude request: system prompt + live website catalogue (cached) + chat + photos.
const P = $('Prepare Chat').first().json;
const cfg = $('Config').first().json;
const SYSTEM_PROMPT = __SYSTEM__;
const SCHEMA = __SCHEMA__;

const images = [];
const items = $input.all();
for (let i = 0; i < items.length; i++) {
  const b = items[i].binary && items[i].binary.data;
  if (!b) continue;
  const mime = String(b.mimeType || 'image/jpeg').split(';')[0].trim();
  if (!['image/jpeg', 'image/png', 'image/webp', 'image/gif'].includes(mime)) continue;
  const buf = await this.helpers.getBinaryDataBuffer(i, 'data');
  if (!buf || buf.length === 0 || buf.length > 4.5 * 1024 * 1024) continue;
  images.push({ type: 'image', source: { type: 'base64', media_type: mime, data: buf.toString('base64') } });
}

const chat = (P.history || []).map(m =>
  `[${m.at}] ${m.from}: ${m.text || ''}${m.media ? ' (' + m.media + ')' : ''}`).join('\n');

const userText =
`SHOP INFO:
${JSON.stringify(P.shop, null, 1)}

CUSTOMER FACTS:
${JSON.stringify(P.facts, null, 1)}

CONVERSATION (oldest first, Indian time, last 10 messages):
${chat}

${images.length ? `${images.length} newest customer photo(s) are attached above.` : 'No photo attached.'}
Return the JSON for the customer's latest message(s).`;

const body = {
  model: cfg.AI_MODEL,
  max_tokens: 3000,
  output_config: { effort: 'low', format: { type: 'json_schema', schema: SCHEMA } },
  system: [
    { type: 'text', text: SYSTEM_PROMPT },
    { type: 'text', text: 'WEBSITE CATALOGUE (live from the shop database; sizes_in_stock = sizes with stock > 0):\n' +
        JSON.stringify(P.catalog || []), cache_control: { type: 'ephemeral' } },
  ],
  messages: [{ role: 'user', content: [...images, { type: 'text', text: userText }] }],
};
return [{ json: { body } }];
""".replace("__SYSTEM__", json.dumps(SYSTEM_PROMPT, ensure_ascii=False)).replace("__SCHEMA__", json.dumps(SCHEMA))
code(w, "Build AI Request", build_js, [2420, 300])
w.add("Ask Claude", "n8n-nodes-base.httpRequest", 4.2, {
    "method": "POST", "url": "={{ $('Config').first().json.ANTHROPIC_URL }}",
    "sendHeaders": True,
    "headerParameters": {"parameters": [{"name": "x-api-key", "value": "={{ " + KEY + ".anthropic_key }}"},
                                        {"name": "anthropic-version", "value": "2026-10-21"},
                                        {"name": "content-type", "value": "application/json"}]},
    "sendBody": True, "specifyBody": "json", "jsonBody": "={{ JSON.stringify($json.body) }}",
    "options": {"timeout": 90000}}, [2640, 300], onError="continueRegularOutput",
    retryOnFail=True, maxTries=3, waitBetweenTries=5000)
code(w, "Read AI Answer", r"""
// Parse Claude's JSON. If anything fails, hand the chat to the owner (never guess).
const r = $input.first().json;
const P = $('Prepare Chat').first().json;
let ai = null, err = null;
try {
  if (r.error) throw new Error(typeof r.error === 'string' ? r.error : JSON.stringify(r.error).slice(0, 300));
  if (r.stop_reason === 'refusal') throw new Error('AI declined');
  if (r.stop_reason === 'max_tokens') throw new Error('AI answer too long');
  const t = (r.content || []).filter(b => b.type === 'text').map(b => b.text).join('');
  ai = JSON.parse(t);
  if (typeof ai !== 'object' || ai === null) throw new Error('not an object');
} catch (e) { err = String(e.message || e).slice(0, 200); }
if (!ai) {
  ai = { name: null, product: null, product_id: null, category: null, brand: null, size: null, colour: null,
         budget: null, language: 'mixed', intent: 'other', status: 'warm', needs_human: true,
         handover_reason: 'No AI answer (' + err + ')', image_description: null,
         reply_topic: 'handover', reply_text: null, buttons: null,
         summary_kannada: 'New message. Please check it yourself.' };
}
return [{ json: { p: { message_id: P.message_id, ai } } }];
""", [2860, 300])
rpc(w, "Save AI Result", "wa_save_ai", "={{ JSON.stringify({ p: $json.p }) }}", [3080, 300])
switch(w, "Reply Level Decision", "={{ $json.action }}", ["auto", "draft", "handover"], [3300, 300])
ycloud_send(w, "Send Auto Reply", "$json.business_phone", "$json.to_phone", "$json.reply_text", [3520, 120])
code(w, "Auto Send Result", r"""
const r = $input.first().json;
const s = $('Save AI Result').first().json;
const ok = !r.error && r.status !== 'failed' && (r.id || r.wamid);
return [{ json: { p: { draft_id: s.draft_id, ok: !!ok, wa_message_id: r.wamid || r.id || null,
                       error: ok ? null : JSON.stringify(r.error || r).slice(0, 400) } } }];
""", [3740, 120])
rpc(w, "Log Auto Reply", "wa_draft_result", "={{ JSON.stringify({ p: $json.p }) }}", [3960, 120])
code(w, "Telegram Note (auto)", JS_ESC + r"""
const s = $('Save AI Result').first().json;
const sent = $('Auto Send Result').first().json.p.ok;
if (!s.telegram_chat_id) return [];
const n = s.notify || {};
const text = `${sent ? '🤖 Bot replied' : '⚠️ Bot reply could not be sent'}\n` +
  `👤 ${esc(n.customer)} (${fmtPhone(n.phone)})\n💬 ${esc(n.customer_text)}\n\n↪️ ${esc(s.reply_text)}`;
return [{ json: { chat_id: s.telegram_chat_id, text } }];
""", [4180, 120])
tg_send(w, "Telegram: Auto Reply Note", [4400, 120])
code(w, "Telegram Draft Card", JS_ESC + r"""
// Level 1 / handover: show the owner a draft with Send / Open WhatsApp / Skip buttons.
const s = $input.first().json;
if (!s.telegram_chat_id) return [];
const n = s.notify || {};
const head = [
  n.bulk ? '📦📦 <b>BULK ORDER' + (n.qty ? ' – ' + n.qty + ' pcs' : '') + '</b>' : null,
  n.status === 'hot' ? '🔥 HOT' : '🙂 WARM',
  n.source === 'ad' ? '📣 Ad' : null,
  n.repeat ? '🔁 Returning customer' : '🆕 New customer',
].filter(Boolean).join(' · ');
let stock = '';
if (n.product && n.in_stock === false) stock = `\n📦 ${esc(n.product)} ${esc(n.size || '')}: ❌ out of stock on website → added to Restock list`;
else if (n.product && n.in_stock === true) stock = `\n📦 ${esc(n.product)} ${esc(n.size || '')}: ✅ in stock on website`;
const human = s.action === 'handover' ? `\n⚠️ <b>Needs you:</b> ${esc(n.reason || '')}` : '';
const draft = s.reply_text ? `\n\n✍️ <b>Suggested reply:</b>\n${esc(s.reply_text)}${s.image_url ? '\n📷 + website product photo' : ''}${(!s.image_url && Array.isArray(s.buttons) && s.buttons.length) ? '\n🔘 Buttons: ' + s.buttons.map(esc).join(' | ') : ''}` : '';
const text = (`${head}\n👤 <b>${esc(n.customer)}</b> (${fmtPhone(n.phone)})\n💬 ${esc(n.customer_text)}` +
  `\n📝 ${esc(n.summary || '')}${stock}${human}${draft}`).slice(0, 3900);
const wa_link = 'https://wa.me/' + n.phone + (s.reply_text ? '?text=' + encodeURIComponent(String(s.reply_text).slice(0, 1500)) : '');
return [{ json: { chat_id: s.telegram_chat_id, text, draft_id: s.draft_id, wa_link } }];
""", [3520, 440])
tg_send(w, "Telegram: Draft For Owner", [3740, 440], buttons=True)

w.link("YCloud Webhook", "Config"); w.link("Config", "Pack Raw Body"); w.link("Pack Raw Body", "Save Message")
w.link("Save Message", "Customer Message?"); w.link("Customer Message?", "Keys"); w.link("Keys", "Wait 45s (customer may send more)")
w.link("Wait 45s (customer may send more)", "Prepare Chat"); w.link("Prepare Chat", "Latest Message?")
w.link("Latest Message?", "Has Photos?")
w.link("Has Photos?", "One Item Per Photo", 0); w.link("Has Photos?", "Build AI Request", 1)
w.link("One Item Per Photo", "Download Photo"); w.link("Download Photo", "Build AI Request")
w.link("Build AI Request", "Ask Claude"); w.link("Ask Claude", "Read AI Answer"); w.link("Read AI Answer", "Save AI Result")
w.link("Save AI Result", "Reply Level Decision")
w.link("Reply Level Decision", "Send Auto Reply", 0)
w.link("Reply Level Decision", "Telegram Draft Card", 1); w.link("Reply Level Decision", "Telegram Draft Card", 2)
w.link("Send Auto Reply", "Auto Send Result"); w.link("Auto Send Result", "Log Auto Reply")
w.link("Log Auto Reply", "Telegram Note (auto)"); w.link("Telegram Note (auto)", "Telegram: Auto Reply Note")
w.link("Telegram Draft Card", "Telegram: Draft For Owner")
w.dump("1-customer-messages.json", "sgWaFlowInbound1")

# ==================================================================================
# Workflow 2: Telegram (owner presses Send / Skip, /start links the owner)
# ==================================================================================
t = WF("SG WhatsApp 2 - Telegram buttons")
t.add("Telegram Webhook", "n8n-nodes-base.webhook", 2, {
    "httpMethod": "POST", "path": "sg-telegram-in", "responseMode": "onReceived",
    "options": {"responseCode": 200}}, [0, 300], webhookId=nid())
config_node(t, [220, 300])
keys_node(t, [330, 460])
code(t, "Route", r"""
// Only Telegram knows the secret header (set by the database when the owner saved the token).
const hook = $('Telegram Webhook').first().json;
const k = $('Keys').first().json;
const h = hook.headers || {};
if (!k.telegram_secret || h['x-telegram-bot-api-secret-token'] !== k.telegram_secret) return [];
const u = hook.body || {};
if (u.callback_query) {
  const cq = u.callback_query;
  const [act, id] = String(cq.data || '').split(':');
  return [{ json: { type: 'button', act, draft_id: id || null, chat_id: String(cq.message.chat.id),
                    query_id: cq.id, message_id: cq.message.message_id, old_text: cq.message.text || '' } }];
}
if (u.message) {
  const m = u.message;
  const st = String(m.text || '').match(/^\/start(?:\s+(\S+))?/);
  return [{ json: { type: st ? 'start' : 'other', code: st && st[1] ? st[1] : '', chat_id: String(m.chat.id),
                    name: [m.from && m.from.first_name, m.from && m.from.last_name].filter(Boolean).join(' ') } }];
}
return [];
""", [440, 300])
switch(t, "Message Type", "={{ $json.type }}", ["start", "button", "other"], [660, 300])
rpc(t, "Link Owner Telegram", "wa_set_telegram", "={{ JSON.stringify({ p_chat: $json.chat_id, p_name: $json.name, p_code: $json.code }) }}", [880, 100])
code(t, "Start Reply", r"""
const r = $input.first().json; const R = $('Route').first().json;
return [{ json: { chat_id: R.chat_id, text: r.msg || 'OK' } }];
""", [1100, 100])
tg_send(t, "Telegram: Start Reply", [1320, 100])
code(t, "Other Reply", r"""
const R = $('Route').first().json; const cfg = $('Config').first().json;
return [{ json: { chat_id: R.chat_id, text: 'This bot only sends WhatsApp alerts. Full list: ' + cfg.PAGE_URL } }];
""", [880, 520])
tg_send(t, "Telegram: Other Reply", [1100, 520])
rpc(t, "Take Draft", "wa_take_draft", "={{ JSON.stringify({ p_draft: $json.draft_id, p_chat: $json.chat_id, p_do: $json.act === 'send' ? 'send' : 'skip' }) }}", [880, 300])
if_true(t, "Send Now?", "={{ $json.ok === true && $json.do === 'send' }}", [1100, 300])
ycloud_send(t, "Send Via WhatsApp API", "$json.business_phone", "$json.to_phone", "$json.text", [1320, 220])
code(t, "Send Result", r"""
const r = $input.first().json; const R = $('Route').first().json;
const ok = !r.error && r.status !== 'failed' && (r.id || r.wamid);
return [{ json: { p: { draft_id: R.draft_id, ok: !!ok, wa_message_id: r.wamid || r.id || null,
                       error: ok ? null : JSON.stringify(r.error || r).slice(0, 400) } } }];
""", [1540, 220])
rpc(t, "Log Sent Reply", "wa_draft_result", "={{ JSON.stringify({ p: $json.p }) }}", [1760, 220])
code(t, "Sent Text", r"""
const R = $('Route').first().json; const ok = $('Send Result').first().json.p.ok;
const now = new Date().toLocaleTimeString('en-IN', { timeZone: 'Asia/Kolkata', hour: '2-digit', minute: '2-digit' });
return [{ json: { query_id: R.query_id, chat_id: R.chat_id, message_id: R.message_id,
  answer: ok ? '✅ Sent' : '⚠️ Could not send. Send it from your WhatsApp app.',
  new_text: (R.old_text + '\n\n' + (ok ? '✅ Sent ' + now : '⚠️ Could not send')).slice(0, 4000) } }];
""", [1980, 220])
code(t, "Not Sent Text", r"""
const r = $input.first().json; const R = $('Route').first().json;
const skipped = r.ok === true && r.do === 'skip';
return [{ json: { query_id: R.query_id, chat_id: R.chat_id, message_id: R.message_id,
  answer: String(r.msg || 'OK').slice(0, 190),
  new_text: (R.old_text + '\n\n' + (skipped ? '✖️ Skipped' : 'ℹ️ ' + (r.msg || ''))).slice(0, 4000) } }];
""", [1320, 400])
tg_call(t, "Answer Button", "answerCallbackQuery",
        "{ callback_query_id: $json.query_id, text: $json.answer, show_alert: false }", [2200, 300])
code(t, "Keep Text", r"""
// The answer node returns Telegram's reply; take our texts from whichever branch ran.
const src = $('Sent Text').isExecuted ? $('Sent Text').first().json : $('Not Sent Text').first().json;
return [{ json: src }];
""", [2420, 300])
tg_call(t, "Update Telegram Message", "editMessageText",
        "{ chat_id: $json.chat_id, message_id: $json.message_id, text: $json.new_text, disable_web_page_preview: true }", [2640, 300])

t.link("Telegram Webhook", "Config"); t.link("Config", "Keys"); t.link("Keys", "Route"); t.link("Route", "Message Type")
t.link("Message Type", "Link Owner Telegram", 0); t.link("Message Type", "Take Draft", 1); t.link("Message Type", "Other Reply", 2)
t.link("Link Owner Telegram", "Start Reply"); t.link("Start Reply", "Telegram: Start Reply")
t.link("Other Reply", "Telegram: Other Reply")
t.link("Take Draft", "Send Now?")
t.link("Send Now?", "Send Via WhatsApp API", 0); t.link("Send Now?", "Not Sent Text", 1)
t.link("Send Via WhatsApp API", "Send Result"); t.link("Send Result", "Log Sent Reply"); t.link("Log Sent Reply", "Sent Text")
t.link("Sent Text", "Answer Button"); t.link("Not Sent Text", "Answer Button")
t.link("Answer Button", "Keep Text"); t.link("Keep Text", "Update Telegram Message")
t.dump("2-telegram-buttons.json", "sgWaFlowTelegram")

# ==================================================================================
# Workflow 3: daily follow-up list (8 AM) + weekly report (Monday 9 AM)
# ==================================================================================
r = WF("SG WhatsApp 3 - Daily and weekly reports")
r.add("Every Day 8 AM", "n8n-nodes-base.scheduleTrigger", 1.2,
      {"rule": {"interval": [{"field": "cronExpression", "expression": "0 8 * * *"}]}}, [0, 200])
r.add("Every Monday 9 AM", "n8n-nodes-base.scheduleTrigger", 1.2,
      {"rule": {"interval": [{"field": "cronExpression", "expression": "0 9 * * 1"}]}}, [0, 460])
r.add("Run Now (test button)", "n8n-nodes-base.manualTrigger", 1, {}, [0, -40])
config_node(r, [220, 200])
keys_node(r, [220, 360])
code(r, "Which Report?", r"""
// Daily trigger -> daily list, Monday trigger -> weekly report, test button -> both.
const out = [];
const ran = (n) => { try { return $(n).isExecuted; } catch (e) { return false; } };
if (ran('Every Day 8 AM') || ran('Run Now (test button)')) out.push({ json: { report: 'daily' } });
if (ran('Every Monday 9 AM') || ran('Run Now (test button)')) out.push({ json: { report: 'weekly' } });
return out;
""", [330, 200])
switch(r, "Daily Or Weekly", "={{ $json.report }}", ["daily", "weekly"], [440, 320])
rpc(r, "Daily List", "wa_daily", "={{ JSON.stringify({}) }}", [660, 200])
code(r, "Format Daily List", JS_ESC + r"""
const d = $input.first().json; const cfg = $('Config').first().json;
if (!d.telegram_chat_id) return [];
const line = (x, extra) => `• <b>${esc(x.who)}</b> ${fmtPhone(x.phone)}${x.repeat ? ' 🔁' : ''}${x.source === 'ad' ? ' 📣' : ''}` +
  (x.wants ? `\n   ${esc(x.wants)}` : '') + (extra ? `\n   ${extra}` : '') +
  `\n   👉 https://wa.me/${x.phone}`;
const sec = (title, arr, fn, max = 12) => arr && arr.length ?
  `\n\n<b>${title} (${arr.length})</b>\n` + arr.slice(0, max).map(fn).join('\n') + (arr.length > max ? `\n…and ${arr.length - max} more` : '') : '';
let text = `🌅 <b>Today's WhatsApp follow-ups</b> · ${esc(d.generated_at)}`;
text += sec('📦 Bulk orders (check first)', d.bulk, x => line(x, (x.qty ? '<b>' + x.qty + ' pcs</b> · ' : '') + esc(x.summary || '') + (x.waiting ? ' · ⏳ waiting for reply' : '')));
text += sec('⚠️ Needs your reply', d.needs_you, x => line(x, esc(x.reason || x.summary || '')));
text += sec('⏳ Waiting for reply', d.waiting, x => line(x, esc(x.summary || '')));
text += sec('🔔 Follow up (no answer yet)', d.follow_up, x => line(x, 'Last reply: ' + esc(x.last_reply)));
text += sec('📦 Back in stock – notify these customers', d.restock, x =>
  `• <b>${esc(x.who)}</b> ${fmtPhone(x.phone)}\n   Asked for: ${esc(x.asked_for)} ${esc(x.size || '')} (${esc(x.asked)})\n   Now: ${esc(x.now_available)} ₹${esc(x.price)}\n   👉 https://wa.me/${x.phone}?text=${encodeURIComponent('Namaskara sir 🙏 Neevu keliddha ' + (x.asked_for || '') + ' ' + (x.size || '') + ' size stock bandide. Order: ' + x.link)}`);
if (!(d.bulk || []).length && !d.needs_you.length && !d.waiting.length && !d.follow_up.length && !d.restock.length) text += '\n\n✅ All clear today.';
text += `\n\n📋 Full list: ${cfg.PAGE_URL}`;
return [{ json: { chat_id: d.telegram_chat_id, text: text.slice(0, 4000) } }];
""", [880, 200])
tg_send(r, "Telegram: Daily List", [1100, 200])
rpc(r, "Weekly Report", "wa_weekly", "={{ JSON.stringify({}) }}", [660, 460])
code(r, "Format Weekly Report", JS_ESC + r"""
const d = $input.first().json; const cfg = $('Config').first().json;
if (!d.telegram_chat_id) return [];
const src = { ad: '📣 Instagram Ad', organic: '🙂 Direct', unknown: '❓ Unknown' };
const st = d.by_status || {};
let t = `📊 <b>Weekly WhatsApp report</b> · ${esc(d.from)} – ${esc(d.to)}\n\n`;
t += `Total chats: <b>${d.chats}</b> · 🔥 Hot ${st.hot || 0} · 🙂 Warm ${st.warm || 0} · 🧊 Cold ${st.cold || 0} · ✅ Bought ${st.bought || 0} · ❌ Lost ${st.lost || 0}\n`;
t += `🔁 Returning: ${d.repeat_customers} · 📦 Bulk inquiries: ${d.bulk_chats || 0} · 💰 WhatsApp sales: ₹${d.sales_total}\n`;
t += `\n<b>Where customers came from</b>\n` + (d.by_source || []).map(s =>
  `• ${src[s.source] || s.source}: ${s.chats} chats → ${s.bought} bought (${s.chats ? Math.round(100 * s.bought / s.chats) : 0}%) ₹${s.sales}`).join('\n');
t += `\n\n<b>Most asked products</b>\n` + ((d.top_products || []).map(p => `• ${esc(p.product)} – ${p.asks}`).join('\n') || '—');
t += `\n\n<b>Most asked sizes</b>\n` + ((d.top_sizes || []).map(p => `${esc(p.size)} (${p.asks})`).join(' · ') || '—');
t += `\n\n<b>Lost sales – out of stock</b>\n` + ((d.unmet || []).map(u => `• ${esc(u.product)} ${esc(u.size || '')} – ${u.people} people`).join('\n') || '—');
t += `\n\n📋 ${cfg.PAGE_URL}`;
return [{ json: { chat_id: d.telegram_chat_id, text: t.slice(0, 4000) } }];
""", [880, 460])
tg_send(r, "Telegram: Weekly Report", [1100, 460])
r.link("Every Day 8 AM", "Config"); r.link("Every Monday 9 AM", "Config"); r.link("Run Now (test button)", "Config")
r.link("Config", "Keys"); r.link("Keys", "Which Report?")
r.link("Which Report?", "Daily Or Weekly"); r.link("Daily Or Weekly", "Daily List", 0); r.link("Daily Or Weekly", "Weekly Report", 1)
r.link("Daily List", "Format Daily List"); r.link("Format Daily List", "Telegram: Daily List")
r.link("Weekly Report", "Format Weekly Report"); r.link("Format Weekly Report", "Telegram: Weekly Report")
r.dump("3-daily-weekly-reports.json", "sgWaFlowReports1")

# The one credential; install.sh replaces the placeholder with SG_TOKEN
creds = [
    {"id": CRED["bot"]["id"], "name": CRED["bot"]["name"], "type": "httpHeaderAuth",
     "data": {"name": "x-sg-bot-token", "value": "SG_TOKEN_PLACEHOLDER"}},
]
(OUT / "credentials-template.json").write_text(json.dumps(creds, indent=2))
print("ok", [p.name for p in OUT.iterdir()])
