# Sagar Garments – WhatsApp inquiry bot

WhatsApp (YCloud, Coexistence on 9740403332) → n8n on the VisiHost VPS → Claude Haiku (extraction + draft) → Supabase → Telegram alerts + `whatsapp.html` page.

| Path | What |
|---|---|
| `sql/whatsapp-bot.sql` | Tables (`wa_*`), indexes, RLS, bot + admin RPCs. Run once in Supabase SQL Editor (idempotent). |
| `n8n/1-customer-messages.json` | Webhook → verify signature (in SQL) → wait 20 s → AI → save → auto reply (Level 2) or Telegram draft (Level 1). |
| `n8n/2-telegram-buttons.json` | Telegram `/start` links the owner; Send / Skip buttons on drafts. |
| `n8n/3-daily-weekly-reports.json` | 8 AM follow-up list, Monday 9 AM weekly report, manual test button. |
| `n8n/credentials-empty.json` | The 4 credentials with placeholder values (imported by `install.sh`). |
| `n8n/prompt_system.txt`, `n8n/ai_schema.json` | The LLM system prompt and the strict JSON output schema. |
| `n8n/build_workflows.py` | Regenerates the workflow JSON from the prompt/schema (`python3 build_workflows.py n8n/`). |
| `server/install.sh` | One command on the VPS: swap, Docker, n8n 3.5.8 + Caddy HTTPS on `n8n.sagargarments.in`, imports workflows. |
| `../whatsapp.html` | Owner page (Kannada): today's follow-ups, chats, restock list, report, settings/setup. |

Credentials in n8n (Header Auth unless noted): `SG Supabase Bot Token` (`x-sg-bot-token`, token from whatsapp.html › Settings), `Anthropic API Key` (`x-api-key`), `YCloud API Key` (`X-API-Key`), `Telegram Bot (owner alerts)` (Telegram API).

Safety rules enforced in SQL, not in the prompt: product ids must exist, stock/price lines come only from `sg_products`, auto-replies (Level 2) only for safe topics and never with a rupee amount, duplicate webhooks ignored by `wa_message_id`, n8n can call only the `wa_*` bot RPCs.
