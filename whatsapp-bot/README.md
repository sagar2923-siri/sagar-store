# Sagar Garments – WhatsApp inquiry bot

WhatsApp (YCloud, Coexistence on 9740403332) → n8n on the VisiHost VPS → Claude Haiku (extraction + draft) → Supabase → Telegram alerts + `whatsapp.html` page.

| Path | What |
|---|---|
| `sql/whatsapp-bot.sql` | Tables (`wa_*`), indexes, RLS, bot + admin RPCs. Run once in Supabase SQL Editor (idempotent). |
| `n8n/1-customer-messages.json` | Webhook → verify signature (in SQL) → wait 20 s → AI → save → auto reply (Level 2) or Telegram draft (Level 1). |
| `n8n/2-telegram-buttons.json` | Telegram `/start` links the owner; Send / Skip buttons on drafts. |
| `n8n/3-daily-weekly-reports.json` | 8 AM follow-up list, Monday 9 AM weekly report, manual test button. |
| `n8n/credentials-template.json` | The one n8n credential (bot token); `install.sh` fills it from `SG_TOKEN`. |
| `n8n/prompt_system.txt`, `n8n/ai_schema.json` | The LLM system prompt and the strict JSON output schema. |
| `n8n/build_workflows.py` | Regenerates the workflow JSON from the prompt/schema (`python3 build_workflows.py n8n/`). |
| `server/install.sh` | One command on the VPS (copied from whatsapp.html › Settings › Server command, carries `SG_TOKEN`): swap, Docker, n8n 3.5.8 + Caddy HTTPS on `n8n.sagargarments.in` (only `/webhook/*` public, editor closed), imports + starts the 3 workflows. |
| `../admin-whatsapp.html` (old address `whatsapp.html` forwards here) | Owner page (Kannada): today's follow-ups, chats, restock list, report, settings/setup. |

Keys: the owner pastes the Claude, Telegram and YCloud keys in whatsapp.html › Settings › Connect. They are stored in `private.sg_secrets` (`anthropic_api_key`, `wa_telegram_token`, `wa_ycloud_key`); the database then registers the Telegram webhook (with a secret header) and the YCloud webhook endpoint itself via `pg_net`, and saves the YCloud signing secret. n8n reads the keys each run through `wa_bot_config` (bot token required). No one needs to log in to n8n. Telegram owner linking needs the one-time `/start <code>` link shown on the page.

Safety rules enforced in SQL, not in the prompt: product ids must exist, stock/price lines come only from `sg_products`, auto-replies (Level 2) only for safe topics and never with a rupee amount, duplicate webhooks ignored by `wa_message_id`, n8n can call only the `wa_*` bot RPCs.
