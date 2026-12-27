-- =====================================================================
--  Sagar Garments - WhatsApp inquiry bot  (Supabase / Postgres)
--  Run once in Supabase > SQL Editor.  Safe to re-run (idempotent).
--
--  Tables use the prefix wa_ so they never clash with the store tables
--  (sg_products, sg_orders ...).  The spec names map like this:
--    customers -> wa_customers        conversations -> wa_conversations
--    messages  -> wa_messages         inquiries     -> wa_inquiries
--    unmet_demand -> wa_unmet_demand  orders        -> wa_orders
--  Extra: wa_settings (one row), wa_drafts (reply drafts / sends).
--
--  Security model
--   * RLS ON for every table. Only the shop admin (private.is_sg_admin())
--     can read/write them from the browser.
--   * n8n never gets the Supabase service key. It calls a few bot RPCs with
--     the public publishable key + header  x-sg-bot-token: <token>.
--     Only the SHA-256 of that token is stored (private.sg_secrets).
--     The admin creates/rotates the token on the WhatsApp page (Settings).
-- =====================================================================

create extension if not exists pgcrypto;
create schema if not exists private;

-- ---------------------------------------------------------------------
-- 1. Tables
-- ---------------------------------------------------------------------
create table if not exists public.wa_settings (
  id                int primary key default 1 check (id = 1),
  bot_enabled       boolean not null default true,
  reply_level       int     not null default 1 check (reply_level in (1,2)),
  catalog_replies   boolean not null default true,   -- add website price/stock/colour lines + photo to replies
  business_phone    text    not null default '919740403332',
  shop_name         text    not null default 'Sagar Garments',
  shop_address      text    not null default 'Goaves Circle, Shahapur, Belagavi 590003',
  shop_maps_url     text,
  shop_timing       text,                                 -- e.g. 'Mon-Sun 10 AM - 9 PM'
  brands_text       text    not null default 'ZEEL, Duckback, Boss, Techno Sports (rainwear); jackets, shirts, T-shirts, jeans, track pants',
  offer_text        text    not null default 'Police / Govt ID holders get 10% off (show your ID).',
  website_url       text    not null default 'https://sagargarments.in',
  cold_after_hours  int     not null default 48 check (cold_after_hours between 12 and 240),
  telegram_chat_id  text,
  telegram_name     text,
  updated_at        timestamptz not null default now()
);
insert into public.wa_settings (id) values (1) on conflict (id) do nothing;

create table if not exists public.wa_customers (
  id                 uuid primary key default gen_random_uuid(),
  phone              text not null unique check (phone ~ '^[0-9]{10,15}$'),
  name               text,
  wa_profile_name    text,
  first_seen         timestamptz not null default now(),
  last_seen          timestamptz not null default now(),
  city               text,
  notes              text,
  conversation_count int not null default 0
);

create table if not exists public.wa_conversations (
  id              uuid primary key default gen_random_uuid(),
  customer_id     uuid not null references public.wa_customers(id) on delete cascade,
  source          text not null default 'unknown' check (source in ('ad','organic','unknown')),
  ad_headline     text,
  ad_source_id    text,
  ad_source_url   text,
  ctwa_clid       text,
  status          text not null default 'warm' check (status in ('hot','warm','cold','bought','lost')),
  is_repeat       boolean not null default false,
  needs_human     boolean not null default false,
  handover_reason text,
  last_intent     text,
  summary_kannada text,
  ai_last         jsonb,
  started_at      timestamptz not null default now(),
  last_message_at timestamptz not null default now(),
  last_in_at      timestamptz,
  last_out_at     timestamptz,
  processed_upto  timestamptz,            -- newest inbound message the AI has looked at
  closed_at       timestamptz
);

create table if not exists public.wa_messages (
  id              uuid primary key default gen_random_uuid(),
  conversation_id uuid not null references public.wa_conversations(id) on delete cascade,
  customer_id     uuid not null references public.wa_customers(id) on delete cascade,
  direction       text not null check (direction in ('in','out')),
  sender          text not null check (sender in ('customer','owner_app','bot','owner_api')),
  text            text,
  media_type      text,          -- image / video / audio / document / sticker / location ...
  media_url       text,          -- provider download link (may need the provider API key)
  media_id        text,
  wa_message_id   text not null unique,
  created_at      timestamptz not null default now()
);

create table if not exists public.wa_inquiries (
  id              uuid primary key default gen_random_uuid(),
  conversation_id uuid not null references public.wa_conversations(id) on delete cascade,
  message_id      uuid references public.wa_messages(id) on delete set null,
  product         text,
  product_id      text,              -- sg_products.id when the AI matched a website product
  category        text,
  brand           text,
  size            text,
  colour          text,
  budget          numeric,
  intent          text,
  is_in_stock     boolean,           -- null = unknown (never guessed)
  stock_source    text,              -- 'website' | 'owner_reply' | 'owner_marked'
  price_on_site   numeric,
  created_at      timestamptz not null default now()
);

create table if not exists public.wa_unmet_demand (
  id              uuid primary key default gen_random_uuid(),
  customer_id     uuid not null references public.wa_customers(id) on delete cascade,
  conversation_id uuid references public.wa_conversations(id) on delete set null,
  product         text,
  product_id      text,
  category        text,
  brand           text,
  size            text,
  colour          text,
  source          text not null default 'website' check (source in ('website','owner_reply','owner_marked')),
  asked_at        timestamptz not null default now(),
  notified        boolean not null default false,
  notified_at     timestamptz
);

create table if not exists public.wa_orders (
  id              uuid primary key default gen_random_uuid(),
  customer_id     uuid not null references public.wa_customers(id) on delete cascade,
  conversation_id uuid references public.wa_conversations(id) on delete set null,
  invoice_no      text,
  amount          numeric check (amount is null or amount >= 0),
  payment_mode    text check (payment_mode is null or payment_mode in ('upi','online','cash','cod','card','other')),
  utr             text,
  status          text not null default 'paid' check (status in ('pending','paid','shipped','delivered','cancelled','returned')),
  sg_order_id     text unique,       -- linked website order (sg_orders.id) if any
  created_at      timestamptz not null default now()
);

create table if not exists public.wa_drafts (
  id              uuid primary key default gen_random_uuid(),
  conversation_id uuid not null references public.wa_conversations(id) on delete cascade,
  message_id      uuid references public.wa_messages(id) on delete set null,
  reply_text      text,
  reply_topic     text,
  mode            text not null check (mode in ('draft','handover','auto')),
  status          text not null default 'pending' check (status in ('pending','sending','sent','superseded','dismissed','failed')),
  sent_via        text,              -- 'api' | 'app'
  error           text,
  created_at      timestamptz not null default now(),
  sent_at         timestamptz
);
alter table public.wa_drafts add column if not exists image_url text;   -- website product photo (jpg/png) sent with the reply
alter table public.wa_drafts add column if not exists buttons jsonb;    -- up to 3 tap options (WhatsApp reply buttons), e.g. ["Yes","No"]

-- Numbers the bot must never answer or record (family, suppliers, staff ...)
create table if not exists public.wa_ignore (
  phone      text primary key check (phone ~ '^[0-9]{10,15}$'),
  label      text,
  created_at timestamptz not null default now()
);
-- Owner typed in the WhatsApp app -> bot stays quiet in that chat for N minutes (0 = never)
alter table public.wa_settings add column if not exists owner_pause_minutes int not null default 120
  check (owner_pause_minutes between 0 and 1440);
alter table public.wa_conversations add column if not exists owner_last_at timestamptz;
alter table public.wa_conversations add column if not exists followed_up_at timestamptz;   -- owner sent one reminder; not asked again until the customer writes
-- "good morning", wishes, "ok", "👍", stickers: no bot reply, not in follow-up lists
alter table public.wa_messages add column if not exists is_social boolean not null default false;
alter table public.wa_conversations add column if not exists last_in_social boolean not null default false;
-- Bulk / wholesale inquiries: always shown first to the owner
alter table public.wa_conversations add column if not exists is_bulk boolean not null default false;
alter table public.wa_conversations add column if not exists bulk_qty int;
alter table public.wa_inquiries add column if not exists quantity int;
create index if not exists wa_conv_bulk_idx on public.wa_conversations (last_message_at desc) where is_bulk;
-- WhatsApp Business app chat history (one-time sync at onboarding): raw events kept for import
create table if not exists public.wa_history_raw (
  id          bigint generated always as identity primary key,
  event_type  text,
  payload     jsonb not null,
  received_at timestamptz not null default now()
);

-- ---------------------------------------------------------------------
-- 2. Indexes
-- ---------------------------------------------------------------------
create index if not exists wa_conv_customer_idx   on public.wa_conversations (customer_id, last_message_at desc);
create index if not exists wa_conv_status_idx     on public.wa_conversations (status, last_message_at desc);
create index if not exists wa_conv_human_idx      on public.wa_conversations (needs_human) where needs_human;
create index if not exists wa_msg_conv_idx        on public.wa_messages (conversation_id, created_at desc);
create index if not exists wa_msg_customer_idx    on public.wa_messages (customer_id, created_at desc);
create index if not exists wa_inq_conv_idx        on public.wa_inquiries (conversation_id, created_at desc);
create index if not exists wa_inq_created_idx     on public.wa_inquiries (created_at desc);
create index if not exists wa_unmet_open_idx      on public.wa_unmet_demand (notified, asked_at desc);
create unique index if not exists wa_unmet_dedupe_idx on public.wa_unmet_demand
  (customer_id, lower(coalesce(product_id, product, category, '')), lower(coalesce(size,'')), lower(coalesce(colour,'')))
  where not notified;
create index if not exists wa_orders_customer_idx on public.wa_orders (customer_id, created_at desc);
create index if not exists wa_drafts_conv_idx     on public.wa_drafts (conversation_id, status);
create index if not exists wa_drafts_pending_idx  on public.wa_drafts (created_at desc) where status = 'pending';

-- ---------------------------------------------------------------------
-- 3. Row level security (admin only from the browser)
-- ---------------------------------------------------------------------
do $$
declare t text;
begin
  foreach t in array array['wa_settings','wa_customers','wa_conversations','wa_messages',
                           'wa_inquiries','wa_unmet_demand','wa_orders','wa_drafts','wa_ignore','wa_history_raw'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('drop policy if exists %I on public.%I', t || '_admin_all', t);
    execute format('create policy %I on public.%I for all to authenticated
                      using ((select private.is_sg_admin())) with check ((select private.is_sg_admin()))',
                   t || '_admin_all', t);
    execute format('revoke all on public.%I from anon', t);
    execute format('grant select, insert, update, delete on public.%I to authenticated', t);
  end loop;
end $$;

-- ---------------------------------------------------------------------
-- 4. Private helpers
-- ---------------------------------------------------------------------
-- Is the caller n8n with the right bot token?
create or replace function private.wa_bot_ok()
returns boolean language plpgsql stable security definer set search_path = '' as $$
declare v_tok text; v_hash text;
begin
  v_tok := coalesce(nullif(current_setting('request.headers', true), '')::json ->> 'x-sg-bot-token', '');
  if length(v_tok) < 32 then return false; end if;
  select value into v_hash from private.sg_secrets where name = 'wa_bot_token_sha256';
  return v_hash is not null and v_hash = encode(extensions.digest(v_tok, 'sha256'), 'hex');
end $$;

create or replace function private.wa_digits(p text)
returns text language sql immutable set search_path = '' as $$
  select case
    when length(regexp_replace(coalesce(p,''), '\D', '', 'g')) = 10
      then '91' || regexp_replace(p, '\D', '', 'g')
    else regexp_replace(coalesce(p,''), '\D', '', 'g') end
$$;

-- Website stock check for one product (+ size / colour). Never guesses.
create or replace function private.wa_stock(p_product_id text, p_size text, p_colour text)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare
  r public.sg_products%rowtype;
  v jsonb; v_rows jsonb; v_avail text[]; v_stock int; v_price numeric; v_mrp numeric;
  v_cols text[]; v_img text;
  v_size text := upper(nullif(trim(coalesce(p_size,'')),''));
  v_col  text := lower(nullif(trim(coalesce(p_colour,'')),''));
begin
  if p_product_id is null then return null; end if;
  select * into r from public.sg_products where id = p_product_id;
  if not found then return null; end if;
  begin v := nullif(r.variants_json,'')::jsonb; exception when others then v := null; end;

  if v is not null and jsonb_typeof(v) = 'array' and jsonb_array_length(v) > 0 then
    select jsonb_agg(e) into v_rows from jsonb_array_elements(v) e
     where (v_col is null or coalesce(e->>'color','') = '' or lower(e->>'color') like '%' || v_col || '%');
    select array_agg(z order by private.wa_size_rank(z), z) into v_avail
      from (select distinct upper(trim(e->>'size')) z from jsonb_array_elements(coalesce(v_rows,'[]'::jsonb)) e
             where coalesce((e->>'stock')::int,0) > 0 and coalesce(trim(e->>'size'),'') <> '') q;
    -- colours that have stock (all colours of the product, not only the asked one)
    select array_agg(distinct initcap(trim(e->>'color')) order by initcap(trim(e->>'color')))
      into v_cols from jsonb_array_elements(v) e
     where coalesce((e->>'stock')::int,0) > 0 and coalesce(trim(e->>'color'),'') <> '';
    -- photo of the asked colour (WhatsApp images must be jpg/png)
    select e->>'img' into v_img from jsonb_array_elements(coalesce(v_rows,'[]'::jsonb)) e
     where coalesce(e->>'img','') ~* '^https://.*\.(jpe?g|png)(\?.*)?$'
     order by coalesce((e->>'stock')::int,0) > 0 desc limit 1;
    if v_size is not null then
      select coalesce(sum(coalesce((e->>'stock')::int,0)),0), max((e->>'price')::numeric), max((e->>'mrp')::numeric)
        into v_stock, v_price, v_mrp
        from jsonb_array_elements(coalesce(v_rows,'[]'::jsonb)) e
       where upper(e->>'size') = v_size;
    else
      select coalesce(sum(coalesce((e->>'stock')::int,0)),0) into v_stock
        from jsonb_array_elements(coalesce(v_rows,'[]'::jsonb)) e;
    end if;
  else
    -- simple product without variants: one stock number for all listed sizes
    v_avail := case when r.stock > 0 then
                 array(select upper(trim(s)) from unnest(string_to_array(coalesce(r.sizes,''), ',')) s where trim(s) <> '')
               else '{}'::text[] end;
    v_stock := case when v_size is null or v_size = any(v_avail) then r.stock else 0 end;
  end if;

  return jsonb_build_object(
    'product_id', r.id, 'name', r.name, 'brand', r.brand, 'category', r.category,
    'size', v_size, 'colour', p_colour,
    'in_stock', coalesce(v_stock,0) > 0,
    'stock', coalesce(v_stock,0),
    'price', coalesce(v_price, r.price), 'mrp', coalesce(v_mrp, r.mrp),
    'sizes_in_stock', to_jsonb(coalesce(v_avail,'{}'::text[])),
    'colours_in_stock', to_jsonb(coalesce(v_cols,'{}'::text[])),
    'colour_found', (v_col is null or jsonb_array_length(coalesce(v_rows,'[]'::jsonb)) > 0),
    'img', coalesce(v_img, case when coalesce(r.img,'') ~* '^https://.*\.(jpe?g|png)(\?.*)?$' then r.img end),
    'link', 'https://sagargarments.in/p/' || r.id);   -- share page: WhatsApp shows the product photo + name
end $$;

-- Size order for lists: XS S M L XL XXL 3XL 4XL 5XL, then numbers (28 30 32 / 6 7 8), then the rest
create or replace function private.wa_size_rank(p text)
returns int language sql immutable set search_path = '' as $$
  select case upper(trim(coalesce(p,'')))
    when 'XS' then 1 when 'S' then 2 when 'M' then 3 when 'L' then 4 when 'XL' then 5
    when 'XXL' then 6 when '2XL' then 6 when 'XXXL' then 7 when '3XL' then 7 when '4XL' then 8 when '5XL' then 9
    when 'FREE' then 10 when 'FREE SIZE' then 10
    else case when trim(coalesce(p,'')) ~ '^[0-9]+(\.[0-9]+)?$' then 100 + (trim(p))::numeric::int else 1000 end end
$$;

-- Compact website catalogue for the AI (only facts from the database)
create or replace function private.wa_catalog()
returns jsonb language sql stable security definer set search_path = '' as $$
  select coalesce(jsonb_agg(x order by x->>'category', x->>'name'), '[]'::jsonb) from (
    select jsonb_build_object(
      'id', p.id, 'name', p.name, 'brand', p.brand, 'category', p.category,
      'price', p.price, 'mrp', p.mrp, 'added', p.created_at::date,
      'colours', (select coalesce(jsonb_agg(distinct e->>'color'), '[]'::jsonb)
                    from jsonb_array_elements(case when coalesce(p.variants_json,'') like '[%' then p.variants_json::jsonb else '[]'::jsonb end) e
                   where coalesce(e->>'color','') <> ''),
      'sizes_in_stock', (private.wa_stock(p.id, null, null)) -> 'sizes_in_stock') x
    from public.sg_products p
    order by p.created_at desc
    limit 300) s
$$;

-- Newest products that have stock (for "new stock bandide?") - website data only
drop function if exists private.wa_new_arrivals(int);
-- p_like: optional word the products must contain in category or name (e.g. 'jacket')
create or replace function private.wa_new_arrivals(p_limit int default 5, p_like text default null)
returns text language sql stable security definer set search_path = '' as $$
  select string_agg(format(E'• %s – ₹%s%s\n  %s', y.name, y.price,
                           case when jsonb_array_length(y.s->'sizes_in_stock') > 0
                                then ' – Sizes ' || (select string_agg(z, ', ') from jsonb_array_elements_text(y.s->'sizes_in_stock') z)
                                else '' end,
                           y.s->>'link'), E'\n' order by y.created_at desc)
    from (select x.* from (
            select p.name, p.price, p.created_at, private.wa_stock(p.id, null, null) s
              from public.sg_products p
             where nullif(p_like, '') is null
                or lower(coalesce(p.category,'') || ' ' || coalesce(p.name,'')) like '%' || lower(p_like) || '%'
             order by p.created_at desc limit 40) x
           where (x.s->>'in_stock')::boolean
           order by x.created_at desc
           limit greatest(1, least(coalesce(p_limit, 5), 10))) y
$$;

-- Main garment word from what the customer asked ("Jackets" -> 'jacket', "track pant" -> 'pant')
create or replace function private.wa_category_word(p text)
returns text language sql immutable set search_path = '' as $$
  select case
    when p is null then null
    when lower(p) ~ '(jacket|jackit|hoodie|sweat)' then 'jacket'
    when lower(p) ~ '(rain|raincoat)' then 'rain'
    when lower(p) ~ '(t-?shirt|tee)' then 't-shirt'
    when lower(p) ~ 'shirt' then 'shirt'
    when lower(p) ~ '(track|jogger|lower)' then 'track'
    when lower(p) ~ '(jean|denim)' then 'jean'
    when lower(p) ~ '(short)' then 'short'
    when lower(p) ~ '(pant|trouser)' then 'pant'
    when lower(p) ~ '(shoe|sandal|slipper|chappal|footwear)' then 'foot'
    else null end
$$;

-- How many website orders this mobile number has placed (not cancelled)
create or replace function private.wa_site_orders(p_phone text)
returns int language sql stable security definer set search_path = '' as $$
  select count(*)::int from public.sg_orders x
   where (right(regexp_replace(coalesce(x.phone,''), '\D', '', 'g'), 10) = right(p_phone, 10)
       or right(regexp_replace(coalesce(x.delivery_phone,''), '\D', '', 'g'), 10) = right(p_phone, 10))
     and length(right(p_phone, 10)) = 10
     and coalesce(x.status,'') not in ('Cancelled','Expired','Rejected')
$$;
revoke all on function private.wa_site_orders(text) from public, anon, authenticated;

-- Fill name / city from earlier website orders (same mobile), else a real-looking WhatsApp profile name
create or replace function private.wa_fill_customer(p_customer uuid)
returns void language plpgsql security definer set search_path = '' as $$
declare c public.wa_customers%rowtype; o record;
begin
  select * into c from public.wa_customers where id = p_customer;
  if not found then return; end if;
  select coalesce(nullif(trim(x.delivery_name),''), nullif(trim(x.customer_name),'')) nm, nullif(trim(x.city),'') city
    into o
    from public.sg_orders x
   where right(regexp_replace(coalesce(x.phone,''), '\D', '', 'g'), 10) = right(c.phone, 10)
      or right(regexp_replace(coalesce(x.delivery_phone,''), '\D', '', 'g'), 10) = right(c.phone, 10)
   order by x.created_at desc limit 1;
  update public.wa_customers
     set name = coalesce(name, left(o.nm, 80),
                         case when coalesce(wa_profile_name,'') ~ '[A-Za-z\u0C80-\u0CFF\u0900-\u097F].*[A-Za-z\u0C80-\u0CFF\u0900-\u097F]'
                              then left(trim(wa_profile_name), 80) end),
         city = coalesce(city, left(initcap(o.city), 60))
   where id = c.id;
exception when others then null;   -- never block an incoming message
end $$;
revoke all on function private.wa_fill_customer(uuid) from public, anon, authenticated;

-- Social-only message? (greetings, wishes, thanks, ok, emoji, sticker). "hi"/"hello" are NOT social:
-- from a new customer they usually start an inquiry and get the greeting reply.
create or replace function private.wa_is_social(p_text text, p_media text)
returns boolean language sql immutable set search_path = '' as $$
  select case
    when p_media in ('sticker','reaction') and coalesce(trim(p_text),'') = '' then true
    when p_media is not null then false                     -- photos etc.: the AI decides
    when coalesce(trim(p_text),'') = '' then false
    when p_text !~ '[A-Za-z0-9\u0C80-\u0CFF\u0900-\u097F]' then true      -- only emoji / punctuation
    else lower(trim(p_text)) ~ ('^(\s|[!.,~*🙏👍👌😊🙂😀😄❤️♥️🌹🌸🌺🌞☀️🌙✨🎉💐🪔🎊-])*('
      || 'good\s*(morning|mrng|mng|night|nite|nyt|evening|eve|afternoon|day)|gm|gn|gud\s*(morning|mrng|night|nyt)'
      || '|very\s+good\s+(morning|night)|happy\s+[a-z]+(\s+[a-z]+)?(\s+(to\s+you|sir|anna|all))?'
      || '|ok+|okay|okk+|k+|kk+|fine|done|noted|thanks?|thank\s*(you|u)|thanku|thnx|thx|tq|ty|welcome|same\s+to\s+you'
      || '|ಶುಭೋದಯ|ಶುಭ\s*ರಾತ್ರಿ|ಶುಭ\s*ಸಂಜೆ|ಧನ್ಯವಾದ(ಗಳು)?|ಸರಿ|ಓಕೆ|ಹಬ್ಬದ\s+ಶುಭಾಶಯ(ಗಳು)?|ಶುಭಾಶಯ(ಗಳು)?'
      || ')(\s+(sir|anna|madam|ji|bro|ri|sar|ಸರ್|ಅಣ್ಣ))?(\s|[!.,~*🙏👍👌😊🙂😀😄❤️♥️🌹🌸🌺🌞☀️🌙✨🎉💐🪔🎊-])*$')
  end
$$;

-- Words the owner uses when something is NOT in stock (English, Kanglish, Kannada, Hindi)
create or replace function private.wa_says_no_stock(p text)
returns boolean language sql immutable set search_path = '' as $$
  select coalesce(p,'') ~* '(no\s*stock|out\s*of\s*stock|stock\s*(illa|ella|ila|nahi|nahin|khali|khatam|not\s*available|finished)|not\s*available|sold\s*out|khali|ಸ್ಟಾಕ್\s*ಇಲ್ಲ|ಸ್ಟಾಕ್\s*ಖಾಲಿ|ಖಾಲಿ\s*ಆಗಿದೆ|ಲಭ್ಯವಿಲ್ಲ|ಇಲ್ಲ\s*ಸರ್)'
$$;

-- ---------------------------------------------------------------------
-- 5. Bot RPC 1: store one webhook event (customer message or owner echo)
--    p = { event_id, kind:'in'|'echo', wa_message_id, customer_phone,
--          profile_name, text, media_type, media_url, media_id,
--          sent_at, referral:{source_type, source_id, source_url, headline, ctwa_clid} }
-- ---------------------------------------------------------------------
create or replace function public.wa_ingest(p jsonb)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_phone text := private.wa_digits(p->>'customer_phone');
  v_kind  text := coalesce(p->>'kind','in');
  v_at    timestamptz := coalesce(nullif(p->>'sent_at','')::timestamptz, now());
  v_text  text := nullif(trim(coalesce(p->>'text','')), '');
  c public.wa_customers%rowtype;
  cv public.wa_conversations%rowtype;
  v_msg_id uuid; v_new_conv boolean := false; v_ref jsonb := p->'referral';
  v_inq public.wa_inquiries%rowtype;
  s public.wa_settings%rowtype;
begin
  if not private.wa_bot_ok() then raise exception 'not allowed' using errcode = '42501'; end if;
  if v_phone !~ '^[0-9]{10,15}$' or coalesce(p->>'wa_message_id','') = '' then
    return jsonb_build_object('skip', true, 'reason', 'bad payload');
  end if;
  select * into s from public.wa_settings where id = 1;
  if v_phone = private.wa_digits(s.business_phone) then
    return jsonb_build_object('skip', true, 'reason', 'own number');
  end if;
  -- family / suppliers / staff: not stored, never answered
  if exists (select 1 from public.wa_ignore where phone = v_phone) then
    return jsonb_build_object('skip', true, 'reason', 'ignored number');
  end if;
  -- duplicate webhook? (provider retries)
  if exists (select 1 from public.wa_messages where wa_message_id = p->>'wa_message_id') then
    return jsonb_build_object('skip', true, 'reason', 'duplicate');
  end if;

  insert into public.wa_customers (phone, wa_profile_name, first_seen, last_seen)
  values (v_phone, nullif(p->>'profile_name',''), v_at, v_at)
  on conflict (phone) do update
     set last_seen = greatest(public.wa_customers.last_seen, excluded.last_seen),
         wa_profile_name = coalesce(excluded.wa_profile_name, public.wa_customers.wa_profile_name)
  returning * into c;
  if v_kind = 'in' and (c.name is null or c.city is null) then
    perform private.wa_fill_customer(c.id);
    select * into c from public.wa_customers where id = c.id;
  end if;

  -- current conversation = latest one, unless it is older than 14 days or already closed
  select * into cv from public.wa_conversations
   where customer_id = c.id order by last_message_at desc limit 1;
  if not found or cv.last_message_at < v_at - interval '14 days' or cv.status in ('bought','lost')
     or cv.closed_at is not null then
    if v_kind = 'echo' and not found then
      -- owner wrote first to a brand-new contact: still open a conversation
      null;
    end if;
    insert into public.wa_conversations (customer_id, source, started_at, last_message_at, is_repeat)
    values (c.id, 'unknown', v_at, v_at,
            c.conversation_count > 0
            or exists (select 1 from public.wa_orders o where o.customer_id = c.id)
            or private.wa_site_orders(c.phone) > 0
            or exists (select 1 from public.wa_unmet_demand u where u.customer_id = c.id))
    returning * into cv;
    update public.wa_customers set conversation_count = conversation_count + 1 where id = c.id;
    v_new_conv := true;
  end if;

  -- ad or organic (Click-to-WhatsApp ads carry a referral block)
  if v_kind = 'in' and v_ref is not null and jsonb_typeof(v_ref) = 'object' and v_ref <> '{}'::jsonb then
    update public.wa_conversations
       set source = 'ad',
           ad_headline = coalesce(ad_headline, nullif(v_ref->>'headline','')),
           ad_source_id = coalesce(ad_source_id, nullif(v_ref->>'source_id','')),
           ad_source_url = coalesce(ad_source_url, nullif(v_ref->>'source_url','')),
           ctwa_clid = coalesce(ctwa_clid, nullif(v_ref->>'ctwa_clid',''))
     where id = cv.id;
  elsif v_kind = 'in' and cv.source = 'unknown' then
    update public.wa_conversations set source = 'organic' where id = cv.id;
  end if;

  insert into public.wa_messages (conversation_id, customer_id, direction, sender, text,
                                  media_type, media_url, media_id, wa_message_id, created_at, is_social)
  values (cv.id, c.id, case when v_kind = 'echo' then 'out' else 'in' end,
          case when v_kind = 'echo' then 'owner_app' else 'customer' end,
          v_text, nullif(p->>'media_type',''), nullif(p->>'media_url',''), nullif(p->>'media_id',''),
          p->>'wa_message_id', v_at,
          v_kind = 'in' and private.wa_is_social(v_text, nullif(p->>'media_type','')))
  on conflict (wa_message_id) do nothing
  returning id into v_msg_id;
  if v_msg_id is null then return jsonb_build_object('skip', true, 'reason', 'duplicate'); end if;

  if v_kind = 'echo' then
    update public.wa_conversations
       set last_out_at = greatest(coalesce(last_out_at, v_at), v_at),
           owner_last_at = greatest(coalesce(owner_last_at, v_at), v_at),
           last_message_at = greatest(last_message_at, v_at),
           status = case when status = 'cold' then 'warm' else status end
     where id = cv.id;
    -- owner answered in the app -> older bot drafts are no longer needed
    update public.wa_drafts set status = 'superseded'
     where conversation_id = cv.id and status = 'pending';
    -- owner said "no stock" -> record unmet demand from the latest inquiry
    if private.wa_says_no_stock(v_text) then
      select * into v_inq from public.wa_inquiries
       where conversation_id = cv.id and created_at > v_at - interval '3 days'
       order by created_at desc limit 1;
      if found then
        update public.wa_inquiries set is_in_stock = false, stock_source = 'owner_reply' where id = v_inq.id;
        insert into public.wa_unmet_demand (customer_id, conversation_id, product, product_id, category, brand, size, colour, source, asked_at)
        values (c.id, cv.id, v_inq.product, v_inq.product_id, v_inq.category, v_inq.brand, v_inq.size, v_inq.colour, 'owner_reply', v_inq.created_at)
        on conflict do nothing;
      end if;
    end if;
    return jsonb_build_object('skip', true, 'reason', 'owner echo stored', 'conversation_id', cv.id);
  end if;

  update public.wa_conversations
     set last_in_social = case when v_at >= coalesce(last_in_at, '-infinity'::timestamptz)
                               then private.wa_is_social(v_text, nullif(p->>'media_type','')) else last_in_social end,
         last_in_at = greatest(coalesce(last_in_at, v_at), v_at),
         last_message_at = greatest(last_message_at, v_at),
         status = case when status = 'cold' and not private.wa_is_social(v_text, nullif(p->>'media_type',''))
                       then 'warm' else status end
   where id = cv.id;

  return jsonb_build_object(
    'skip', not s.bot_enabled,
    'reason', case when s.bot_enabled then null else 'bot switched off' end,
    'conversation_id', cv.id, 'customer_id', c.id, 'message_id', v_msg_id,
    'wa_message_id', p->>'wa_message_id', 'new_conversation', v_new_conv);
end $$;

-- ---------------------------------------------------------------------
-- 5b. Bot RPC 1b: raw YCloud webhook -> verify signature -> wa_ingest
--     n8n passes the exact raw body and the YCloud-Signature header.
--     Header format: t=<unix seconds>,s=<hex HMAC-SHA256 of "t.rawbody">
-- ---------------------------------------------------------------------
create or replace function public.wa_webhook(p_raw text, p_sig text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_secret text; v_t text; v_s text; ev jsonb; m jsonb; v_type text; v_kind text;
  v_mtype text; v_media jsonb; v_text text; v_ref jsonb;
begin
  if not private.wa_bot_ok() then raise exception 'not allowed' using errcode = '42501'; end if;
  select value into v_secret from private.sg_secrets where name = 'wa_ycloud_webhook_secret';
  if v_secret is null then
    return jsonb_build_object('skip', true, 'reason', 'webhook secret not set (WhatsApp page > Settings)');
  end if;
  v_t := substring(coalesce(p_sig,'') from 't=([0-9]+)');
  v_s := lower(substring(coalesce(p_sig,'') from 's=([0-9a-fA-F]+)'));
  if v_t is null or v_s is null
     or abs(extract(epoch from now()) - v_t::bigint) > 3600
     or v_s <> encode(extensions.hmac(convert_to(v_t || '.' || p_raw, 'UTF8'), convert_to(v_secret, 'UTF8'), 'sha256'), 'hex') then
    return jsonb_build_object('skip', true, 'reason', 'bad signature');
  end if;

  begin ev := p_raw::jsonb; exception when others then
    return jsonb_build_object('skip', true, 'reason', 'not json');
  end;
  v_type := ev->>'type';
  if v_type = 'whatsapp.inbound_message.received' then
    m := ev->'whatsappInboundMessage'; v_kind := 'in';
  elsif v_type = 'whatsapp.smb.message.echoes' then
    m := ev->'whatsappMessage'; v_kind := 'echo';
  elsif v_type ilike '%history%' or v_type ilike '%smb%state%' then
    insert into public.wa_history_raw (event_type, payload) values (v_type, ev);
    return jsonb_build_object('skip', true, 'reason', 'history event stored');
  else
    return jsonb_build_object('skip', true, 'reason', 'ignored event ' || coalesce(v_type, '?'));
  end if;
  if m is null or m ? 'groupId' then
    return jsonb_build_object('skip', true, 'reason', 'group or empty');
  end if;

  v_mtype := m->>'type';
  v_media := case when v_mtype in ('image','video','audio','document','sticker') then m->v_mtype end;
  v_text := coalesce(
    m->'text'->>'body',
    v_media->>'caption',
    m->'button'->>'text',
    m->'interactive'->'button_reply'->>'title',
    m->'interactive'->'list_reply'->>'title',
    case when v_mtype = 'location' then
      format('[location %s,%s] %s', m->'location'->>'latitude', m->'location'->>'longitude',
             coalesce(m->'location'->>'address', m->'location'->>'name', '')) end,
    case when v_mtype = 'reaction' then '[reaction ' || coalesce(m->'reaction'->>'emoji','') || ']' end);
  if v_mtype = 'reaction' then
    return jsonb_build_object('skip', true, 'reason', 'reaction');
  end if;
  -- a deleted ("This message was deleted") or system message must never start or steer a reply
  if v_mtype in ('revoke', 'revoked', 'deleted', 'system', 'ephemeral', 'unknown') then
    return jsonb_build_object('skip', true, 'reason', 'deleted or system message');
  end if;
  v_ref := m->'referral';

  return public.wa_ingest(jsonb_build_object(
    'kind', v_kind,
    'wa_message_id', coalesce(m->>'wamid', m->>'id'),
    'customer_phone', case when v_kind = 'in' then m->>'from' else m->>'to' end,
    'profile_name', m->'customerProfile'->>'name',
    'text', v_text,
    'media_type', case when v_mtype = 'text' then null else v_mtype end,
    'media_url', v_media->>'link',
    'media_id', v_media->>'id',
    'sent_at', coalesce(m->>'sendTime', m->>'createTime', ev->>'createTime'),
    'referral', case when v_ref is null or jsonb_typeof(v_ref) <> 'object' then null else
      jsonb_build_object('source_type', v_ref->>'source_type', 'source_id', v_ref->>'source_id',
                         'source_url', v_ref->>'source_url', 'headline', v_ref->>'headline',
                         'ctwa_clid', v_ref->>'ctwa_clid') end));
end $$;

-- ---------------------------------------------------------------------
-- 6. Bot RPC 2: after a short wait, build everything the AI needs.
--    Returns skip=true if a newer customer message arrived (debounce).
-- ---------------------------------------------------------------------
create or replace function public.wa_prepare(p_message_id uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  m public.wa_messages%rowtype; cv public.wa_conversations%rowtype; c public.wa_customers%rowtype;
  s public.wa_settings%rowtype; v_hist jsonb; v_imgs jsonb; v_facts jsonb;
begin
  if not private.wa_bot_ok() then raise exception 'not allowed' using errcode = '42501'; end if;
  begin perform private.wa_review_check(); exception when others then null; end;
  select * into m from public.wa_messages where id = p_message_id;
  if not found then return jsonb_build_object('skip', true, 'reason', 'missing'); end if;
  if exists (select 1 from public.wa_messages
              where conversation_id = m.conversation_id and direction = 'in'
                and (created_at > m.created_at or (created_at = m.created_at and id > m.id))) then
    return jsonb_build_object('skip', true, 'reason', 'newer message will be processed');
  end if;
  select * into cv from public.wa_conversations where id = m.conversation_id;
  select * into c  from public.wa_customers where id = m.customer_id;
  select * into s  from public.wa_settings where id = 1;

  -- only "good morning" / "ok" / 👍 / sticker since the AI last looked -> no AI, no reply
  if not exists (select 1 from public.wa_messages
                  where conversation_id = cv.id and direction = 'in' and not is_social
                    and created_at > coalesce(cv.processed_upto, '-infinity'::timestamptz)) then
    update public.wa_conversations set processed_upto = greatest(coalesce(processed_upto, m.created_at), m.created_at)
     where id = cv.id;
    return jsonb_build_object('skip', true, 'reason', 'greeting / social message');
  end if;
  -- only messages WhatsApp does not pass on (view-once photo, poll, new message types) -> owner sees them in the app
  if not exists (select 1 from public.wa_messages
                  where conversation_id = cv.id and direction = 'in' and not is_social
                    and created_at > coalesce(cv.processed_upto, '-infinity'::timestamptz)
                    and not (coalesce(media_type,'') = 'unsupported' and coalesce(text,'') = '')) then
    update public.wa_conversations set processed_upto = greatest(coalesce(processed_upto, m.created_at), m.created_at),
           summary_kannada = coalesce(summary_kannada, 'Sent a message the bot cannot read – see it in the WhatsApp app')
     where id = cv.id;
    return jsonb_build_object('skip', true, 'reason', 'unsupported message (see WhatsApp app)');
  end if;

  -- last 10 messages of this customer (across conversations, oldest first)
  select coalesce(jsonb_agg(jsonb_build_object(
           'at', to_char(x.created_at at time zone 'Asia/Kolkata', 'DD Mon HH24:MI'),
           'from', case x.sender when 'customer' then 'CUSTOMER' when 'bot' then 'SHOP (bot)' else 'SHOP (owner)' end,
           'text', coalesce(x.text, ''),
           'media', x.media_type) order by x.created_at), '[]'::jsonb)
    into v_hist
    from (select * from public.wa_messages where customer_id = c.id order by created_at desc limit 10) x;

  -- images the AI has not seen yet (max 2, newest first)
  select coalesce(jsonb_agg(jsonb_build_object('wa_message_id', x.wa_message_id, 'url', x.media_url)), '[]'::jsonb)
    into v_imgs
    from (select * from public.wa_messages
           where conversation_id = cv.id and direction = 'in' and media_type = 'image'
             and media_url is not null
             and created_at > coalesce(cv.processed_upto, '-infinity'::timestamptz)
           order by created_at desc limit 2) x;

  v_facts := jsonb_build_object(
    'customer_name_known', c.name,
    'whatsapp_profile_name', c.wa_profile_name,
    'city', c.city,
    'first_seen', to_char(c.first_seen at time zone 'Asia/Kolkata', 'DD Mon YYYY'),
    'repeat_customer', cv.is_repeat,
    'previous_conversations', greatest(c.conversation_count - 1, 0),
    'came_from_ad', cv.source = 'ad',
    'ad_headline', cv.ad_headline,
    'past_unmet_requests', (select coalesce(jsonb_agg(jsonb_build_object(
          'product', coalesce(u.product, u.category), 'size', u.size, 'colour', u.colour,
          'asked', to_char(u.asked_at at time zone 'Asia/Kolkata', 'DD Mon YYYY'))), '[]'::jsonb)
        from public.wa_unmet_demand u where u.customer_id = c.id and not u.notified),
    'past_orders', (select count(*) from public.wa_orders o where o.customer_id = c.id),
    'past_website_orders', private.wa_site_orders(c.phone));

  return jsonb_build_object(
    'skip', false,
    'conversation_id', cv.id, 'customer_id', c.id, 'message_id', m.id,
    'customer_phone', c.phone,
    'history', v_hist, 'images', v_imgs, 'facts', v_facts,
    'catalog', private.wa_catalog(),
    'shop', jsonb_build_object(
       'name', s.shop_name, 'address', s.shop_address, 'maps', s.shop_maps_url,
       'timing', s.shop_timing, 'brands', s.brands_text, 'offer', s.offer_text,
       'website', s.website_url),
    'reply_level', s.reply_level,
    'catalog_replies', s.catalog_replies,
    'business_phone', s.business_phone,
    'telegram_chat_id', s.telegram_chat_id);
end $$;

-- ---------------------------------------------------------------------
-- 7. Bot RPC 3: save the AI result, check stock, decide what to do.
--    p = { message_id, ai:{...the JSON from the LLM...} }
--    returns { action:'auto'|'draft'|'handover'|'none', draft_id, reply_text,
--              to_phone, notify:{...} }
-- ---------------------------------------------------------------------
create or replace function public.wa_save_ai(p jsonb)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  ai jsonb := p->'ai';
  m public.wa_messages%rowtype; cv public.wa_conversations%rowtype; c public.wa_customers%rowtype;
  s public.wa_settings%rowtype;
  v_pid text; v_stock jsonb; v_in_stock boolean; v_status text; v_new_status text;
  v_reply text := nullif(trim(coalesce(ai->>'reply_text','')), '');
  v_topic text := coalesce(ai->>'reply_topic', 'none');
  v_human boolean := coalesce((ai->>'needs_human')::boolean, true);
  v_reason text := nullif(ai->>'handover_reason','');
  v_intent text := coalesce(ai->>'intent','other');
  v_action text; v_draft uuid; v_fact text; v_unmet boolean := false; v_img text; v_cols text;
  v_budget numeric;
  v_owner_recent boolean;
  v_qty int; v_bulk boolean; v_like text;
  v_buttons jsonb; v_b text;
begin
  if not private.wa_bot_ok() then raise exception 'not allowed' using errcode = '42501'; end if;
  -- tap options: 1-3 distinct short strings (WhatsApp limit 20 characters each; longer ones are dropped)
  if jsonb_typeof(ai->'buttons') = 'array' then
    v_buttons := '[]'::jsonb;
    for v_b in select trim(e) from jsonb_array_elements_text(ai->'buttons') x(e) where length(trim(coalesce(e,''))) between 1 and 20 loop
      if jsonb_array_length(v_buttons) < 3
         and not exists (select 1 from jsonb_array_elements_text(v_buttons) b where lower(b) = lower(v_b)) then
        v_buttons := v_buttons || to_jsonb(v_b);
      end if;
    end loop;
    if jsonb_array_length(v_buttons) = 0 then v_buttons := null; end if;
  end if;
  select * into m from public.wa_messages where id = (p->>'message_id')::uuid;
  if not found then return jsonb_build_object('action','none','reason','missing message'); end if;
  select * into cv from public.wa_conversations where id = m.conversation_id;
  select * into c  from public.wa_customers where id = m.customer_id;
  select * into s  from public.wa_settings where id = 1;

  -- 1. product id must really exist on the website; otherwise forget it
  v_pid := nullif(ai->>'product_id','');
  if v_pid is not null and not exists (select 1 from public.sg_products where id = v_pid) then
    v_pid := null;
  end if;
  begin v_budget := nullif(regexp_replace(coalesce(ai->>'budget',''), '[^0-9.]', '', 'g'), '')::numeric;
  exception when others then v_budget := null; end;
  begin v_qty := nullif(regexp_replace(coalesce(ai->>'quantity',''), '[^0-9]', '', 'g'), '')::int;
  exception when others then v_qty := null; end;

  -- bulk / wholesale -> always the owner, flagged on the conversation
  v_bulk := coalesce((ai->>'is_bulk')::boolean, false) or coalesce(v_qty, 0) >= 10;
  if v_bulk then
    v_human := true;
    v_reason := '📦 Bulk order' || coalesce(' (' || v_qty || ' pcs)', '') || coalesce(' – ' || v_reason, '');
    if v_topic not in ('handover') then v_topic := 'handover'; end if;
    update public.wa_conversations set is_bulk = true, bulk_qty = greatest(coalesce(bulk_qty, 0), coalesce(v_qty, 0))
     where id = cv.id;
  end if;
  -- customer asks "are you a bot?" -> honest reply (from the prompt) + owner alerted
  if coalesce((ai->>'asks_if_bot')::boolean, false) then
    v_human := true;
    v_reason := coalesce(v_reason, 'Customer asked if they are talking to a bot – please reply yourself');
  end if;

  -- 2. deterministic stock check (website stock only, never the AI)
  if v_pid is not null then
    v_stock := private.wa_stock(v_pid, ai->>'size', ai->>'colour');
    v_in_stock := case when nullif(ai->>'size','') is null then null else (v_stock->>'in_stock')::boolean end;
  end if;

  -- 3. inquiry row (only when the customer asked about something concrete)
  if coalesce(ai->>'product','') <> '' or coalesce(ai->>'category','') <> '' or v_pid is not null
     or coalesce(ai->>'size','') <> '' or v_bulk then
    insert into public.wa_inquiries (conversation_id, message_id, product, product_id, category, brand,
                                     size, colour, budget, intent, is_in_stock, stock_source, price_on_site, created_at, quantity)
    values (cv.id, m.id, coalesce(nullif(ai->>'product',''), v_stock->>'name'), v_pid,
            coalesce(nullif(ai->>'category',''), v_stock->>'category'),
            coalesce(nullif(ai->>'brand',''), v_stock->>'brand'),
            upper(nullif(ai->>'size','')), nullif(ai->>'colour',''), v_budget, v_intent,
            v_in_stock, case when v_in_stock is null then null else 'website' end,
            (v_stock->>'price')::numeric, m.created_at, v_qty);
  end if;

  -- 4. unmet demand: website product + asked size is out of stock
  if v_in_stock is false then
    insert into public.wa_unmet_demand (customer_id, conversation_id, product, product_id, category, brand, size, colour, source, asked_at)
    values (c.id, cv.id, v_stock->>'name', v_pid, v_stock->>'category', v_stock->>'brand',
            upper(nullif(ai->>'size','')), nullif(ai->>'colour',''), 'website', m.created_at)
    on conflict do nothing;
    v_unmet := true;
  end if;

  -- 5. status: hot / warm (never downgrade hot inside a conversation)
  v_new_status := case
    when v_bulk or v_intent in ('price','size','buy','pay') or v_pid is not null
         or coalesce(ai->>'product','') <> '' or coalesce(ai->>'category','') <> '' then 'hot'
    else 'warm' end;
  v_status := case when cv.status = 'hot' then 'hot'
                   when cv.status in ('bought','lost') then cv.status
                   else v_new_status end;

  update public.wa_conversations
     set status = v_status,
         last_intent = v_intent,
         summary_kannada = coalesce(nullif(ai->>'summary_kannada',''), summary_kannada),
         needs_human = v_human,
         handover_reason = case when v_human then v_reason else null end,
         ai_last = ai,
         processed_upto = greatest(coalesce(processed_upto, m.created_at), m.created_at)
   where id = cv.id;

  -- a name the customer said beats the WhatsApp profile name; the owner's own edits are kept
  if nullif(trim(coalesce(ai->>'name','')),'') is not null
     and (c.name is null or c.name = c.wa_profile_name) then
    update public.wa_customers set name = left(trim(ai->>'name'), 80) where id = c.id;
  end if;
  if c.city is null and nullif(trim(coalesce(ai->>'city','')),'') is not null then
    update public.wa_customers set city = left(initcap(trim(ai->>'city')), 60) where id = c.id;
  end if;

  -- 6. older pending drafts are replaced by this one
  update public.wa_drafts set status = 'superseded'
   where conversation_id = cv.id and status = 'pending';

  if v_reply is null and not v_human then
    if v_topic = 'none' and v_pid is null and coalesce(ai->>'product','') = '' and coalesce(ai->>'category','') = ''
       and m.created_at >= coalesce(cv.last_in_at, m.created_at) then
      update public.wa_messages set is_social = true where id = m.id;
      update public.wa_conversations set last_in_social = true where id = cv.id;
    end if;
    return jsonb_build_object('action','none','status',v_status);
  end if;

  -- 7. website fact line + photo (built here from sg_products, never written by the AI)
  if v_stock is not null and s.catalog_replies then
    -- written like a salesman talking, not a list (prices/stock still only from the database)
    v_cols := case when jsonb_array_length(v_stock->'colours_in_stock') > 0 then
                (select string_agg(x, ', ') from jsonb_array_elements_text(v_stock->'colours_in_stock') x)
              end;
    v_fact := case
      -- asked colour does not exist / has no stock
      when nullif(ai->>'colour','') is not null and (not (v_stock->>'colour_found')::boolean
             or (v_in_stock is null and jsonb_array_length(v_stock->'sizes_in_stock') = 0)) then
        format(E'\n\nSorry sir, %s in %s is not available right now.%s\n%s',
               v_stock->>'name', ai->>'colour',
               coalesce(' We have it in ' || v_cols || '.', ''), v_stock->>'link')
      when v_in_stock is true then
        format(E'\n\n%s%s is ₹%s%s, and %s is available.%s\nYou can order here: %s', v_stock->>'name',
               coalesce(' in ' || nullif(ai->>'colour',''), ''),
               v_stock->>'price',
               case when (v_stock->>'mrp')::numeric > (v_stock->>'price')::numeric
                    then format(' (MRP ₹%s)', v_stock->>'mrp') else '' end,
               coalesce('size ' || (v_stock->>'size'), 'it'),
               case when v_cols is not null and nullif(ai->>'colour','') is null then ' Colours: ' || v_cols || '.' else '' end,
               v_stock->>'link')
      when v_in_stock is false then
        format(E'\n\nSorry sir, size %s of %s is finished right now. We will message you as soon as it is back.%s',
               v_stock->>'size', v_stock->>'name',
               case when jsonb_array_length(v_stock->'sizes_in_stock') > 0 then
                 ' Sizes available now: ' || (select string_agg(x, ', ') from jsonb_array_elements_text(v_stock->'sizes_in_stock') x)
                 || E'.\n' || (v_stock->>'link') else '' end)
      when v_in_stock is null and jsonb_array_length(v_stock->'sizes_in_stock') > 0 then
        format(E'\n\n%s is ₹%s. Sizes available: %s.%s\nYou can order here: %s', v_stock->>'name', v_stock->>'price',
               (select string_agg(x, ', ') from jsonb_array_elements_text(v_stock->'sizes_in_stock') x),
               coalesce(' Colours: ' || v_cols || '.', ''), v_stock->>'link')
      else null end;
    if v_topic = 'product_info' and v_fact is not null then v_img := v_stock->>'img'; end if;
  end if;
  -- "new stock bandide?" -> newest in-stock products from the website
  if v_topic = 'new_arrivals' and s.catalog_replies then
    v_like := private.wa_category_word(coalesce(nullif(ai->>'category',''), ai->>'product'));
    v_fact := (select E'\n\n🆕 New arrivals' || case when v_like is not null then coalesce(' – ' || nullif(trim(ai->>'category'),''), '') else '' end || E':\n' || t
                 from private.wa_new_arrivals(5, v_like) t where t is not null);
    if v_fact is null then v_topic := 'handover'; v_human := true;
      v_reason := coalesce(v_reason, 'Asked for new ' || case when v_like is not null then coalesce(nullif(trim(ai->>'category'),''), v_like) else 'stock' end || ', but none in stock on the website');
      update public.wa_conversations set needs_human = true, handover_reason = v_reason where id = cv.id;
    end if;
  end if;

  -- 8. owner is chatting in the WhatsApp app -> bot stays quiet (no draft, no alert)
  v_owner_recent := s.owner_pause_minutes > 0 and cv.owner_last_at is not null
                    and cv.owner_last_at > now() - make_interval(mins => s.owner_pause_minutes);
  if v_owner_recent and not v_bulk then
    return jsonb_build_object('action', 'none', 'reason', 'owner is chatting', 'status', v_status);
  end if;

  -- 9. decide: auto (Level 2 safe topics only) / draft / handover
  v_action := case
    when v_human then 'handover'
    when s.reply_level = 2 and not v_owner_recent and v_reply is not null
         and v_reply !~* '(₹|rs\.?\s*[0-9]|[0-9]+\s*(rs|rupees|/-))'           -- AI must never write prices
         and (v_topic in ('location_timing','brands','offer','ask_product_size','ask_address_payment','greeting')
              or (v_topic = 'product_info' and s.catalog_replies and v_in_stock is true)
              or (v_topic = 'new_arrivals' and v_fact is not null))
         and not (v_topic = 'location_timing' and s.shop_timing is null
                  and v_reply ~* '(\m(time|timing|open|opens|close|closes|am|pm)\M|[0-9]\s*(am|pm)|ಸಮಯ|ಗಂಟೆ)')
      then 'auto'
    else 'draft' end;

  if v_reply is null then v_buttons := null; end if;
  -- buttons must be in the same script as the reply (Kannada / Devanagari / English letters), else drop them
  if v_buttons is not null and exists (
       select 1 from jsonb_array_elements_text(v_buttons) b
       where (case when b ~ '[ಀ-೿]' then 'kn' when b ~ '[ऀ-ॿ]' then 'dev' else 'lat' end)
          <> (case when v_reply ~ '[ಀ-೿]' then 'kn' when v_reply ~ '[ऀ-ॿ]' then 'dev' else 'lat' end)) then
    v_buttons := null;
  end if;
  insert into public.wa_drafts (conversation_id, message_id, reply_text, reply_topic, mode, status, image_url, buttons)
  values (cv.id, m.id, coalesce(v_reply, '') || coalesce(v_fact, ''), v_topic, v_action,
          case when v_action = 'auto' then 'sending' else 'pending' end, v_img, v_buttons)
  returning id into v_draft;

  return jsonb_build_object(
    'action', v_action, 'draft_id', v_draft,
    'reply_text', nullif(coalesce(v_reply, '') || coalesce(v_fact, ''), ''),
    'image_url', v_img,
    'buttons', v_buttons,
    'to_phone', c.phone, 'business_phone', s.business_phone,
    'telegram_chat_id', s.telegram_chat_id,
    'status', v_status,
    'notify', jsonb_build_object(
      'customer', coalesce(c.name, c.wa_profile_name, '+' || c.phone),
      'phone', c.phone,
      'repeat', cv.is_repeat, 'source', cv.source, 'status', v_status,
      'summary', ai->>'summary_kannada',
      'reason', v_reason, 'unmet', v_unmet,
      'product', coalesce(v_stock->>'name', ai->>'product', ai->>'category'),
      'size', upper(nullif(ai->>'size','')), 'in_stock', v_in_stock,
      'bulk', v_bulk, 'qty', v_qty,
      'customer_text', left(coalesce(m.text, '[' || coalesce(m.media_type,'') || ']'), 300)));
end $$;

-- ---------------------------------------------------------------------
-- 8. Bot RPC 4: result of an API send (auto reply or Telegram "Send")
-- ---------------------------------------------------------------------
create or replace function public.wa_draft_result(p jsonb)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare d public.wa_drafts%rowtype; cv public.wa_conversations%rowtype;
begin
  if not private.wa_bot_ok() then raise exception 'not allowed' using errcode = '42501'; end if;
  select * into d from public.wa_drafts where id = (p->>'draft_id')::uuid;
  if not found then return jsonb_build_object('ok', false); end if;
  select * into cv from public.wa_conversations where id = d.conversation_id;
  if coalesce((p->>'ok')::boolean, false) then
    update public.wa_drafts set status = 'sent', sent_via = 'api', sent_at = now(), error = null where id = d.id;
    insert into public.wa_messages (conversation_id, customer_id, direction, sender, text, wa_message_id, created_at)
    values (cv.id, cv.customer_id, 'out', case when d.mode = 'auto' then 'bot' else 'owner_api' end,
            d.reply_text, coalesce(nullif(p->>'wa_message_id',''), 'api-' || d.id::text), now())
    on conflict (wa_message_id) do nothing;
    update public.wa_conversations set last_out_at = now(), last_message_at = now() where id = cv.id;
  elsif d.mode = 'auto' then
    -- (27-12) an automatic reply that WhatsApp refused becomes a normal draft for the owner,
    -- so the chat never ends up with no answer from anyone
    update public.wa_drafts set status = 'pending', mode = 'draft',
           error = left('Auto send failed: ' || coalesce(p->>'error','send failed'), 500) where id = d.id;
  else
    update public.wa_drafts set status = 'failed', error = left(coalesce(p->>'error','send failed'), 500) where id = d.id;
  end if;
  return jsonb_build_object('ok', true);
end $$;

-- ---------------------------------------------------------------------
-- 9. Bot RPC 5: Telegram buttons  (send / skip) and /start linking
-- ---------------------------------------------------------------------
create or replace function public.wa_take_draft(p_draft uuid, p_chat text, p_do text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare d public.wa_drafts%rowtype; cv public.wa_conversations%rowtype; c public.wa_customers%rowtype;
        s public.wa_settings%rowtype;
begin
  if not private.wa_bot_ok() then raise exception 'not allowed' using errcode = '42501'; end if;
  select * into s from public.wa_settings where id = 1;
  if s.telegram_chat_id is null or s.telegram_chat_id <> p_chat then
    return jsonb_build_object('ok', false, 'msg', 'This Telegram account is not allowed');
  end if;
  select * into d from public.wa_drafts where id = p_draft for update;
  if not found then return jsonb_build_object('ok', false, 'msg', 'Draft not found'); end if;
  if d.status <> 'pending' then
    return jsonb_build_object('ok', false, 'msg',
      case d.status when 'sent' then 'Already sent'
                    when 'superseded' then 'A newer message came in, or you already replied'
                    else 'This draft is closed' end);
  end if;
  if p_do = 'skip' then
    update public.wa_drafts set status = 'dismissed' where id = d.id;
    return jsonb_build_object('ok', true, 'do', 'skip', 'msg', 'Skipped');
  end if;
  select * into cv from public.wa_conversations where id = d.conversation_id;
  select * into c from public.wa_customers where id = cv.customer_id;
  if cv.last_in_at is null or cv.last_in_at < now() - interval '23 hours 50 minutes' then
    return jsonb_build_object('ok', false, 'msg', '24-hour window is over. Send it from your WhatsApp app (free).');
  end if;
  if coalesce(trim(d.reply_text), '') = '' then
    return jsonb_build_object('ok', false, 'msg', 'Draft is empty. Reply yourself in WhatsApp.');
  end if;
  update public.wa_drafts set status = 'sending' where id = d.id;
  return jsonb_build_object('ok', true, 'do', 'send', 'to_phone', c.phone,
                            'business_phone', s.business_phone, 'text', d.reply_text, 'image_url', d.image_url,
                            'buttons', d.buttons);
end $$;

-- (Telegram linking moved to section 13: needs the one-time code from the owner page)
drop function if exists public.wa_set_telegram(text, text);

-- ---------------------------------------------------------------------
-- 10. Daily maintenance + follow-up list (shared by bot and admin page)
-- ---------------------------------------------------------------------
create or replace function private.wa_maintain()
returns void language plpgsql security definer set search_path = '' as $$
declare s public.wa_settings%rowtype;
begin
  select * into s from public.wa_settings where id = 1;
  -- COLD: we answered last and the customer did not reply in N hours
  update public.wa_conversations
     set status = 'cold'
   where status in ('hot','warm')
     and last_out_at is not null
     and last_out_at >= coalesce(last_in_at, '-infinity'::timestamptz)
     and last_out_at < now() - make_interval(hours => s.cold_after_hours);
  -- LOST: cold and silent for 30 days
  update public.wa_conversations set status = 'lost', closed_at = now()
   where status = 'cold' and last_message_at < now() - interval '30 days';
  -- BOUGHT: link website orders placed by the same mobile number
  insert into public.wa_orders (customer_id, conversation_id, invoice_no, amount, payment_mode, utr, status, sg_order_id, created_at)
  select cv.customer_id, cv.id, o.id, o.total_amount,
         case upper(o.payment_method) when 'ONLINE' then 'online' when 'UPI' then 'upi' when 'COD' then 'cod' else 'other' end,
         coalesce(o.rzp_payment_id, o.utr_ref),
         case when o.status ilike '%cancel%' then 'cancelled' when o.status ilike '%deliver%' then 'delivered'
              when o.status ilike '%ship%' then 'shipped' else 'paid' end,
         o.id, o.created_at
    from public.sg_orders o
    join public.wa_customers c on right(c.phone, 10) = right(regexp_replace(coalesce(o.phone,''), '\D', '', 'g'), 10)
    join lateral (select * from public.wa_conversations x
                   where x.customer_id = c.id and x.started_at <= o.created_at
                   order by x.started_at desc limit 1) cv on true
   where o.created_at > now() - interval '60 days'
     and coalesce(o.status,'') not ilike '%expired%'
     and (o.payment_verified or upper(o.payment_method) = 'COD')
  on conflict (sg_order_id) do nothing;
  update public.wa_conversations cv set status = 'bought', needs_human = false
   where cv.status <> 'bought'
     and exists (select 1 from public.wa_orders o where o.conversation_id = cv.id and o.status <> 'cancelled');
end $$;

create or replace function private.wa_followups()
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v jsonb;
begin
  with conv as (
    select cv.*, c.phone, coalesce(c.name, c.wa_profile_name, '+' || c.phone) as who,
           (select coalesce(i.product, i.category) || coalesce(' · ' || i.size, '')
              from public.wa_inquiries i where i.conversation_id = cv.id
             order by i.created_at desc limit 1) as wants,
           (select d.reply_text from public.wa_drafts d
             where d.conversation_id = cv.id and d.status = 'pending' order by d.created_at desc limit 1) as draft
      from public.wa_conversations cv join public.wa_customers c on c.id = cv.customer_id
     where cv.status in ('hot','warm','cold') and cv.last_message_at > now() - interval '21 days'
  ),
  restock as (
    select u.id, u.customer_id, c.phone, coalesce(c.name, c.wa_profile_name, '+' || c.phone) as who,
           coalesce(u.product, u.category) as product, u.size, u.colour, u.asked_at,
           st.s as stock
      from public.wa_unmet_demand u
      join public.wa_customers c on c.id = u.customer_id
      cross join lateral (
        select private.wa_stock(u.product_id, u.size, u.colour) s where u.product_id is not null
        union all
        -- not a website product: any website product of same category/brand with that size in stock
        select private.wa_stock(p.id, u.size, u.colour)
          from public.sg_products p
         where u.product_id is null
           and (u.category is not null or u.brand is not null)
           and (u.category is null or p.category ilike '%' || u.category || '%' or u.category ilike '%' || p.category || '%')
           and (u.brand is null or p.brand ilike u.brand)
      ) st
     where not u.notified and (st.s->>'in_stock')::boolean
  )
  select jsonb_build_object(
    'generated_at', to_char(now() at time zone 'Asia/Kolkata', 'DD Mon YYYY HH24:MI'),
    'waiting', (select coalesce(jsonb_agg(jsonb_build_object('conversation_id', id, 'who', who, 'phone', phone,
                   'status', status, 'repeat', is_repeat, 'source', source, 'wants', wants, 'summary', summary_kannada,
                   'draft', draft, 'intent', last_intent, 'last_in', last_in_at, 'since', to_char(last_in_at at time zone 'Asia/Kolkata', 'DD Mon HH24:MI'))
                   order by (status = 'hot') desc, last_in_at), '[]'::jsonb)
                  from conv where last_in_at > coalesce(last_out_at, '-infinity'::timestamptz)
                    and last_in_at > now() - interval '7 days' and not needs_human and not last_in_social
                    and coalesce(summary_kannada, '') not ilike 'not a customer%'),
    'follow_up', (select coalesce(jsonb_agg(jsonb_build_object('conversation_id', id, 'who', who, 'phone', phone,
                   'status', status, 'repeat', is_repeat, 'source', source, 'wants', wants, 'summary', summary_kannada,
                   'last_in', last_in_at, 'last_out', last_out_at,
                   'last_reply', to_char(last_out_at at time zone 'Asia/Kolkata', 'DD Mon HH24:MI'))
                   order by last_out_at), '[]'::jsonb)
                  -- asked for something, we answered, then silence: remind once
                  from conv where (status = 'hot' or wants is not null)
                    and coalesce(last_intent, '') not in ('complaint','pay')
                    and coalesce(followed_up_at, '-infinity'::timestamptz) < coalesce(last_in_at, now())
                    and last_out_at >= coalesce(last_in_at, '-infinity'::timestamptz)
                    and last_out_at between now() - interval '5 days' and now() - interval '20 hours'),
    'bulk', (select coalesce(jsonb_agg(jsonb_build_object('conversation_id', b.id, 'who', b.who, 'phone', b.phone,
                   'qty', b.bulk_qty, 'wants', b.wants, 'summary', b.summary_kannada, 'status', b.status, 'draft', b.draft, 'intent', b.last_intent,
                   'reason', b.handover_reason, 'last_in', b.last_in_at,
                   'since', to_char(b.last_message_at at time zone 'Asia/Kolkata', 'DD Mon HH24:MI'),
                   'waiting', b.last_in_at > coalesce(b.last_out_at, '-infinity'::timestamptz))
                   order by b.last_message_at desc), '[]'::jsonb)
               from (select cv.*, c.phone, coalesce(c.name, c.wa_profile_name, '+' || c.phone) as who,
                            (select string_agg(distinct coalesce(i.product, i.category), ', ')
                               from public.wa_inquiries i where i.conversation_id = cv.id) as wants,
                            (select d.reply_text from public.wa_drafts d where d.conversation_id = cv.id and d.status = 'pending'
                              order by d.created_at desc limit 1) as draft
                       from public.wa_conversations cv join public.wa_customers c on c.id = cv.customer_id
                      where cv.is_bulk and cv.status not in ('bought','lost')
                        and cv.last_message_at > now() - interval '90 days') b),
    'needs_you', (select coalesce(jsonb_agg(jsonb_build_object('conversation_id', id, 'who', who, 'phone', phone,
                   'reason', handover_reason, 'wants', wants, 'summary', summary_kannada, 'repeat', is_repeat,
                   'draft', draft, 'intent', last_intent, 'status', status, 'last_in', last_in_at,
                   'since', to_char(last_in_at at time zone 'Asia/Kolkata', 'DD Mon HH24:MI'))
                   order by last_in_at), '[]'::jsonb)
                  from conv where needs_human and last_in_at > coalesce(last_out_at, '-infinity'::timestamptz)),
    'restock', (select coalesce(jsonb_agg(distinct jsonb_build_object('unmet_id', id, 'who', who, 'phone', phone,
                   'asked_for', product, 'size', size, 'colour', colour,
                   'asked', to_char(asked_at at time zone 'Asia/Kolkata', 'DD Mon YYYY'),
                   'now_available', stock->>'name', 'price', stock->>'price', 'link', stock->>'link')), '[]'::jsonb)
                  from restock),
    'open_unmet', (select count(*) from public.wa_unmet_demand where not notified)
  ) into v;
  return v;
end $$;

create or replace function private.wa_weekly_data(p_days int default 7)
returns jsonb language sql stable security definer set search_path = '' as $$
  with w as (select now() - make_interval(days => p_days) as since),
  conv as (select cv.* from public.wa_conversations cv, w where cv.started_at >= w.since)
  select jsonb_build_object(
    'from', to_char((select since from w) at time zone 'Asia/Kolkata', 'DD Mon'),
    'to',   to_char(now() at time zone 'Asia/Kolkata', 'DD Mon YYYY'),
    'chats', (select count(*) from conv),
    'bulk_chats', (select count(*) from conv where is_bulk),
    'by_status', (select coalesce(jsonb_object_agg(status, n), '{}'::jsonb)
                    from (select status, count(*) n from conv group by status) x),
    'by_source', (select coalesce(jsonb_agg(jsonb_build_object('source', source, 'chats', n, 'bought', b,
                    'sales', amt) order by source), '[]'::jsonb)
                    from (select cv.source, count(distinct cv.id) n,
                                 -- same rule as the "Bought" total: marked Bought, with or without a recorded amount
                                 count(distinct cv.id) filter (where cv.status = 'bought') b,
                                 coalesce(sum(o.amount) filter (where o.status <> 'cancelled'), 0) amt
                            from conv cv left join public.wa_orders o on o.conversation_id = cv.id
                           group by cv.source) x),
    'asked', (select count(*) from conv cv where cv.status = 'bought' or cv.last_intent in ('buy','pay')
                 or exists (select 1 from public.wa_inquiries i where i.conversation_id = cv.id
                             and coalesce(i.product, i.category) is not null)),
    'ready', (select count(*) from conv where status = 'bought' or last_intent in ('buy','pay')),
    'bought_no_amount', (select count(*) from conv cv where cv.status = 'bought'
                 and not exists (select 1 from public.wa_orders o where o.conversation_id = cv.id and o.status <> 'cancelled')),
    -- the same number of days just before, to compare with
    'prev', (select jsonb_build_object('chats', count(cv.id), 'bought', count(*) filter (where cv.status = 'bought'),
                 'sales', (select coalesce(sum(o.amount), 0) from public.wa_orders o where o.status <> 'cancelled'
                            and o.created_at >= w.since - make_interval(days => p_days) and o.created_at < w.since))
               from w left join public.wa_conversations cv
                 on cv.started_at >= w.since - make_interval(days => p_days) and cv.started_at < w.since
              group by w.since),
    -- stock: in / some / out = as found on the website when asked; none = not matched to a website product
    'top_products', (select coalesce(jsonb_agg(jsonb_build_object('product', k, 'asks', n, 'stock', st) order by n desc), '[]'::jsonb)
                       from (select coalesce(i.product, i.category) k, count(*) n,
                                    case when bool_or(i.is_in_stock) and bool_or(not i.is_in_stock) then 'some'
                                         when bool_or(i.is_in_stock) then 'in'
                                         when bool_or(not i.is_in_stock) then 'out'
                                         when bool_or(i.product_id is not null) then null else 'none' end st
                               from public.wa_inquiries i, w
                              where i.created_at >= w.since and coalesce(i.product, i.category) is not null
                              group by 1 order by 2 desc limit 8) x),
    'top_sizes', (select coalesce(jsonb_agg(jsonb_build_object('size', size, 'asks', n) order by n desc), '[]'::jsonb)
                    from (select i.size, count(*) n from public.wa_inquiries i, w
                           where i.created_at >= w.since and i.size is not null
                           group by 1 order by 2 desc limit 6) x),
    'unmet', (select coalesce(jsonb_agg(jsonb_build_object('product', k, 'size', size, 'people', n) order by n desc), '[]'::jsonb)
                from (select coalesce(u.product, u.category) k, u.size, count(distinct u.customer_id) n
                        from public.wa_unmet_demand u, w
                       where u.asked_at >= w.since group by 1, 2 order by 3 desc limit 8) x),
    'repeat_customers', (select count(*) from conv where is_repeat),
    'sales_total', (select coalesce(sum(o.amount), 0) from public.wa_orders o, w
                     where o.created_at >= w.since and o.status <> 'cancelled'));
$$;

-- Bot wrappers (n8n, token)
create or replace function public.wa_daily()
returns jsonb language plpgsql security definer set search_path = '' as $$
begin
  if not private.wa_bot_ok() then raise exception 'not allowed' using errcode = '42501'; end if;
  perform private.wa_maintain();
  return private.wa_followups()
         || jsonb_build_object('telegram_chat_id', (select telegram_chat_id from public.wa_settings where id = 1));
end $$;

create or replace function public.wa_weekly()
returns jsonb language plpgsql security definer set search_path = '' as $$
begin
  if not private.wa_bot_ok() then raise exception 'not allowed' using errcode = '42501'; end if;
  perform private.wa_maintain();
  return private.wa_weekly_data(7)
         || jsonb_build_object('telegram_chat_id', (select telegram_chat_id from public.wa_settings where id = 1));
end $$;

-- ---------------------------------------------------------------------
-- 11. Admin RPCs for the mobile page (logged-in shop admin only)
-- ---------------------------------------------------------------------
create or replace function public.wa_admin_today()
returns jsonb language plpgsql security definer set search_path = '' as $$
begin
  if not private.is_sg_admin() then raise exception 'not allowed' using errcode = '42501'; end if;
  perform private.wa_maintain();
  return private.wa_followups();
end $$;

create or replace function public.wa_admin_report(p_days int default 7)
returns jsonb language plpgsql security definer set search_path = '' as $$
begin
  if not private.is_sg_admin() then raise exception 'not allowed' using errcode = '42501'; end if;
  return private.wa_weekly_data(least(greatest(coalesce(p_days, 7), 1), 120));
end $$;

-- Owner marks "out of stock" for a chat (adds to the restock list)
create or replace function public.wa_admin_mark_unmet(p_conversation uuid, p_product text, p_size text, p_colour text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare cv public.wa_conversations%rowtype;
begin
  if not private.is_sg_admin() then raise exception 'not allowed' using errcode = '42501'; end if;
  select * into cv from public.wa_conversations where id = p_conversation;
  if not found then return jsonb_build_object('ok', false); end if;
  insert into public.wa_unmet_demand (customer_id, conversation_id, product, size, colour, source)
  values (cv.customer_id, cv.id, nullif(trim(p_product),''), upper(nullif(trim(p_size),'')), nullif(trim(p_colour),''), 'owner_marked')
  on conflict do nothing;
  return jsonb_build_object('ok', true);
end $$;

-- Owner records a WhatsApp sale (invoice) -> conversation becomes BOUGHT
create or replace function public.wa_admin_add_order(p_conversation uuid, p_invoice text, p_amount numeric,
                                                     p_mode text, p_utr text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare cv public.wa_conversations%rowtype;
begin
  if not private.is_sg_admin() then raise exception 'not allowed' using errcode = '42501'; end if;
  select * into cv from public.wa_conversations where id = p_conversation;
  if not found then return jsonb_build_object('ok', false); end if;
  insert into public.wa_orders (customer_id, conversation_id, invoice_no, amount, payment_mode, utr, status)
  values (cv.customer_id, cv.id, nullif(trim(p_invoice),''), p_amount, nullif(lower(p_mode),''), nullif(trim(p_utr),''), 'paid');
  update public.wa_conversations set status = 'bought', needs_human = false where id = cv.id;
  update public.wa_drafts set status = 'superseded' where conversation_id = cv.id and status = 'pending';
  return jsonb_build_object('ok', true);
end $$;

-- Create / rotate the n8n bot token. Shown ONCE on the page, only its hash is stored.
create or replace function public.wa_admin_new_bot_token()
returns text language plpgsql security definer set search_path = '' as $$
declare v_tok text := encode(extensions.gen_random_bytes(32), 'hex');
begin
  if not private.is_sg_admin() then raise exception 'not allowed' using errcode = '42501'; end if;
  insert into private.sg_secrets (name, value, updated_at)
  values ('wa_bot_token_sha256', encode(extensions.digest(v_tok, 'sha256'), 'hex'), now())
  on conflict (name) do update set value = excluded.value, updated_at = now();
  return v_tok;
end $$;

create or replace function public.wa_admin_set_webhook_secret(p_secret text)
returns jsonb language plpgsql security definer set search_path = '' as $$
begin
  if not private.is_sg_admin() then raise exception 'not allowed' using errcode = '42501'; end if;
  if length(trim(coalesce(p_secret,''))) < 16 then
    return jsonb_build_object('ok', false, 'msg', 'Secret too short');
  end if;
  insert into private.sg_secrets (name, value, updated_at)
  values ('wa_ycloud_webhook_secret', trim(p_secret), now())
  on conflict (name) do update set value = excluded.value, updated_at = now();
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.wa_admin_bot_status()
returns jsonb language plpgsql security definer set search_path = '' as $$
begin
  if not private.is_sg_admin() then raise exception 'not allowed' using errcode = '42501'; end if;
  return jsonb_build_object(
    'token_set', exists (select 1 from private.sg_secrets where name = 'wa_bot_token_sha256'),
    'webhook_secret_set', exists (select 1 from private.sg_secrets where name = 'wa_ycloud_webhook_secret'),
    'token_updated', (select to_char(updated_at at time zone 'Asia/Kolkata', 'DD Mon YYYY HH24:MI')
                        from private.sg_secrets where name = 'wa_bot_token_sha256'),
    'last_message', (select to_char(max(created_at) at time zone 'Asia/Kolkata', 'DD Mon HH24:MI') from public.wa_messages),
    'messages_today', (select count(*) from public.wa_messages
                        where created_at >= date_trunc('day', now() at time zone 'Asia/Kolkata') at time zone 'Asia/Kolkata'));
end $$;

-- Do-not-reply list (family, suppliers ...). p_forget = also delete what was saved for that number.
create or replace function public.wa_admin_ignore(p_phone text, p_label text, p_forget boolean)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v_phone text := private.wa_digits(p_phone);
begin
  if not private.is_sg_admin() then raise exception 'not allowed' using errcode = '42501'; end if;
  if v_phone !~ '^[0-9]{10,15}$' then return jsonb_build_object('ok', false, 'msg', 'Invalid phone number'); end if;
  insert into public.wa_ignore (phone, label) values (v_phone, nullif(trim(coalesce(p_label,'')),''))
  on conflict (phone) do update set label = coalesce(excluded.label, public.wa_ignore.label);
  if coalesce(p_forget, false) then
    delete from public.wa_customers where phone = v_phone;   -- cascades to chats, messages, drafts
  end if;
  return jsonb_build_object('ok', true, 'phone', v_phone);
end $$;

-- ---------------------------------------------------------------------
-- 12. Grants: bot RPCs callable with the publishable key (token checked
--     inside), admin RPCs only for logged-in users (admin checked inside)
-- ---------------------------------------------------------------------
revoke all on function private.wa_bot_ok() from public, anon, authenticated;
revoke all on function private.wa_stock(text, text, text) from public, anon, authenticated;
revoke all on function private.wa_catalog() from public, anon, authenticated;
revoke all on function private.wa_maintain() from public, anon, authenticated;
revoke all on function private.wa_followups() from public, anon, authenticated;
revoke all on function private.wa_weekly_data(int) from public, anon, authenticated;
revoke all on function private.wa_new_arrivals(int, text) from public, anon, authenticated;

do $$
declare f text;
begin
  foreach f in array array['wa_webhook(text,text)','wa_ingest(jsonb)','wa_prepare(uuid)','wa_save_ai(jsonb)','wa_draft_result(jsonb)',
                           'wa_take_draft(uuid,text,text)','wa_daily()','wa_weekly()'] loop
    execute format('revoke all on function public.%s from public', f);
    execute format('grant execute on function public.%s to anon, authenticated', f);
  end loop;
  foreach f in array array['wa_admin_today()','wa_admin_report(int)','wa_admin_mark_unmet(uuid,text,text,text)',
                           'wa_admin_add_order(uuid,text,numeric,text,text)','wa_admin_new_bot_token()',
                           'wa_admin_set_webhook_secret(text)','wa_admin_bot_status()','wa_admin_ignore(text,text,boolean)'] loop
    execute format('revoke all on function public.%s from public, anon', f);
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
end $$;

-- ---------------------------------------------------------------------
-- 13. Easy connect: the owner pastes keys in the page form, the database
--     registers the Telegram + YCloud webhooks itself (pg_net), n8n reads
--     the keys with its bot token. No n8n login needed.
-- ---------------------------------------------------------------------
create or replace function private.wa_secret(p_name text)
returns text language sql stable security definer set search_path = '' as $$
  select value from private.sg_secrets where name = p_name
$$;

create or replace function private.wa_put_secret(p_name text, p_value text)
returns void language plpgsql security definer set search_path = '' as $$
begin
  if p_value is null then
    delete from private.sg_secrets where name = p_name;
  else
    insert into private.sg_secrets (name, value, updated_at) values (p_name, p_value, now())
    on conflict (name) do update set value = excluded.value, updated_at = now();
  end if;
end $$;

-- pg_net present? (Supabase: yes; local test DB: stubbed)
create or replace function private.wa_has_net()
returns boolean language sql stable set search_path = '' as $$
  select to_regprocedure('net.http_post(text,jsonb,jsonb,jsonb,integer)') is not null
$$;

create or replace function private.wa_n8n_url()
returns text language sql stable security definer set search_path = '' as $$
  select coalesce(private.wa_secret('wa_n8n_url'), 'https://n8n.sagargarments.in')
$$;

-- Log of the automatic connection steps, shown on the page
create or replace function private.wa_log(p_step text, p_ok boolean, p_msg text)
returns void language plpgsql security definer set search_path = '' as $$
begin
  perform private.wa_put_secret('wa_status_' || p_step,
    jsonb_build_object('ok', p_ok, 'msg', left(coalesce(p_msg, ''), 300),
                       'at', to_char(now() at time zone 'Asia/Kolkata', 'DD Mon HH24:MI'))::text);
end $$;

-- Start the web calls (answers are read later by private.wa_collect)
create or replace function private.wa_connect(p_what text, p_force boolean default false)
returns void language plpgsql security definer set search_path = '' as $$
declare v_tok text; v_key text; v_sec text; v_id bigint; v_events jsonb;
begin
  if not private.wa_has_net() then
    perform private.wa_log(p_what, false, 'pg_net missing'); return;
  end if;
  if p_what = 'telegram' then
    v_tok := private.wa_secret('wa_telegram_token');
    if v_tok is null then return; end if;
    v_sec := coalesce(private.wa_secret('wa_telegram_secret'), encode(extensions.gen_random_bytes(24), 'hex'));
    perform private.wa_put_secret('wa_telegram_secret', v_sec);
    if private.wa_secret('wa_tg_link_code') is null then
      perform private.wa_put_secret('wa_tg_link_code', encode(extensions.gen_random_bytes(8), 'hex'));
    end if;
    select net.http_get(url := 'https://api.telegram.org/bot' || v_tok || '/getMe', timeout_milliseconds := 20000) into v_id;
    perform private.wa_put_secret('wa_req_tg_me', v_id::text);
    select net.http_post(url := 'https://api.telegram.org/bot' || v_tok || '/setWebhook',
      body := jsonb_build_object('url', private.wa_n8n_url() || '/webhook/sg-telegram-in', 'secret_token', v_sec,
                                 'allowed_updates', jsonb_build_array('message', 'callback_query'),
                                 'drop_pending_updates', true),
      timeout_milliseconds := 30000) into v_id;
    perform private.wa_put_secret('wa_req_tg_hook', v_id::text);
    perform private.wa_log('telegram', null, 'Connecting…');
  elsif p_what = 'ycloud' then
    v_key := private.wa_secret('wa_ycloud_key');
    if v_key is null then return; end if;
    if private.wa_secret('wa_ycloud_endpoint_id') is not null and not p_force then return; end if;
    -- first try with the history-sync events; wa_collect retries with the 2 basic events if YCloud refuses
    v_events := case when coalesce(private.wa_secret('wa_ycloud_basic'), '') = '1'
      then '["whatsapp.inbound_message.received","whatsapp.smb.message.echoes"]'::jsonb
      else '["whatsapp.inbound_message.received","whatsapp.smb.message.echoes","whatsapp.smb.history"]'::jsonb end;
    select net.http_post(url := 'https://api.ycloud.com/v2/webhookEndpoints',
      body := jsonb_build_object('url', private.wa_n8n_url() || '/webhook/sg-whatsapp-in',
                                 'enabledEvents', v_events, 'description', 'Sagar Garments bot'),
      headers := jsonb_build_object('Content-Type', 'application/json', 'X-API-Key', v_key),
      timeout_milliseconds := 30000) into v_id;
    perform private.wa_put_secret('wa_req_ycloud', v_id::text);
    perform private.wa_log('ycloud', null, 'Connecting…');
  elsif p_what = 'anthropic' then
    v_key := private.wa_secret('anthropic_api_key');
    if v_key is null then return; end if;
    select net.http_get(url := 'https://api.anthropic.com/v1/models',
      headers := jsonb_build_object('x-api-key', v_key, 'anthropic-version', '2023-06-01'),
      timeout_milliseconds := 15000) into v_id;
    perform private.wa_put_secret('wa_req_anthropic', v_id::text);
    perform private.wa_log('anthropic', null, 'Checking…');
  end if;
end $$;

-- Read the answers of the web calls started above
create or replace function private.wa_collect()
returns void language plpgsql security definer set search_path = '' as $$
declare v_req text; r record; j jsonb;
begin
  if not private.wa_has_net() then return; end if;
  perform private.wa_review_check();
  foreach v_req in array array['wa_req_tg_me','wa_req_tg_hook','wa_req_tg_info','wa_req_ycloud','wa_req_anthropic'] loop
    if private.wa_secret(v_req) is null then continue; end if;
    execute 'select status_code, content, timed_out, error_msg from net._http_response where id = $1'
      into r using private.wa_secret(v_req)::bigint;
    if r is null then continue; end if;                       -- answer not here yet
    perform private.wa_put_secret(v_req, null);
    begin j := r.content::jsonb; exception when others then j := null; end;
    if v_req = 'wa_req_tg_me' then
      if r.status_code = 200 and j ? 'result' then
        perform private.wa_put_secret('wa_tg_username', j #>> '{result,username}');
      end if;
    elsif v_req = 'wa_req_tg_hook' and (r.timed_out or r.status_code is null) then
      -- Telegram was slow: ask it whether the webhook is set
      perform private.wa_put_secret('wa_req_tg_info', (select net.http_get(
        url := 'https://api.telegram.org/bot' || private.wa_secret('wa_telegram_token') || '/getWebhookInfo',
        timeout_milliseconds := 20000))::text);
    elsif v_req = 'wa_req_tg_info' then
      perform private.wa_log('telegram', coalesce(j #>> '{result,url}', '') like '%/webhook/sg-telegram-in',
        case when coalesce(j #>> '{result,url}', '') like '%/webhook/sg-telegram-in' then 'Connected'
             else 'Not connected – tap Retry' end);
    elsif v_req = 'wa_req_tg_hook' then
      perform private.wa_log('telegram', r.status_code = 200,
        case when r.status_code = 200 then 'Connected'
             when r.status_code in (401, 404) then 'Wrong Telegram token'
             else '' || coalesce(j ->> 'description', r.error_msg, 'error ' || r.status_code) end);
    elsif v_req = 'wa_req_ycloud' then
      if r.status_code between 200 and 299 and j ? 'secret' then
        perform private.wa_put_secret('wa_ycloud_webhook_secret', j ->> 'secret');
        perform private.wa_put_secret('wa_ycloud_endpoint_id', j ->> 'id');
        perform private.wa_log('ycloud', true, 'Connected' ||
          case when j -> 'enabledEvents' ? 'whatsapp.smb.history' then ' (with chat history)' else '' end);
      elsif r.status_code = 400 and coalesce(private.wa_secret('wa_ycloud_basic'), '') <> '1' then
        perform private.wa_put_secret('wa_ycloud_basic', '1');   -- retry with the 2 basic events
        perform private.wa_put_secret('wa_ycloud_last_error', left(r.content, 500));
        perform private.wa_connect('ycloud', true);
      else
        perform private.wa_put_secret('wa_ycloud_last_error', left(coalesce(r.content, r.error_msg), 500));
        perform private.wa_log('ycloud', false,
          case when r.status_code in (401, 403) then 'Wrong YCloud API key'
               else '' || coalesce(j ->> 'message', j #>> '{error,message}', r.error_msg, 'error ' || r.status_code) end);
      end if;
    elsif v_req = 'wa_req_anthropic' then
      perform private.wa_log('anthropic', r.status_code = 200,
        case when r.status_code = 200 then 'Key is valid'
             when r.status_code = 401 then 'Wrong Claude API key'
             else '' || coalesce(j #>> '{error,message}', r.error_msg, 'error ' || r.status_code) end);
    end if;
  end loop;
end $$;

-- Owner page: save any of the 3 keys (empty = keep the old one). Keys never come back to the page.
create or replace function public.wa_admin_set_keys(p jsonb)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v text;
begin
  if not private.is_sg_admin() then raise exception 'not allowed' using errcode = '42501'; end if;
  v := trim(coalesce(p ->> 'anthropic', ''));
  if v <> '' then
    if v !~ '^sk-ant-' then return jsonb_build_object('ok', false, 'msg', 'Claude API key must start with sk-ant-'); end if;
    perform private.wa_put_secret('anthropic_api_key', v);
    perform private.wa_connect('anthropic');
  end if;
  v := trim(coalesce(p ->> 'telegram', ''));
  if v <> '' then
    if v !~ '^[0-9]{5,}:[A-Za-z0-9_-]{30,}$' then return jsonb_build_object('ok', false, 'msg', 'Telegram token looks wrong (example: 123456:ABC…)'); end if;
    if v is distinct from private.wa_secret('wa_telegram_token') then
      update public.wa_settings set telegram_chat_id = null, telegram_name = null where id = 1;   -- new bot: link again
      perform private.wa_put_secret('wa_tg_link_code', null);
      perform private.wa_put_secret('wa_tg_username', null);
    end if;
    perform private.wa_put_secret('wa_telegram_token', v);
    perform private.wa_connect('telegram');
  end if;
  v := trim(coalesce(p ->> 'ycloud', ''));
  if v <> '' then
    if length(v) < 16 or v ~ '\s' then return jsonb_build_object('ok', false, 'msg', 'YCloud API key looks wrong'); end if;
    if v is distinct from private.wa_secret('wa_ycloud_key') then
      perform private.wa_put_secret('wa_ycloud_endpoint_id', null);
      perform private.wa_put_secret('wa_ycloud_basic', null);
    end if;
    perform private.wa_put_secret('wa_ycloud_key', v);
    perform private.wa_connect('ycloud');
  end if;
  return jsonb_build_object('ok', true);
end $$;

-- Owner page: "Connect again" button (after the server is ready, or if something failed)
create or replace function public.wa_admin_reconnect()
returns jsonb language plpgsql security definer set search_path = '' as $$
begin
  if not private.is_sg_admin() then raise exception 'not allowed' using errcode = '42501'; end if;
  perform private.wa_put_secret('wa_ycloud_basic', null);
  perform private.wa_connect('telegram');
  if private.wa_secret('wa_ycloud_endpoint_id') is null then perform private.wa_connect('ycloud', true); end if;
  perform private.wa_connect('anthropic');
  return jsonb_build_object('ok', true);
end $$;

-- Owner page: one command for the server (contains a fresh bot token; the old one stops working)
create or replace function public.wa_admin_server_command()
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v_tok text := encode(extensions.gen_random_bytes(32), 'hex');
begin
  if not private.is_sg_admin() then raise exception 'not allowed' using errcode = '42501'; end if;
  perform private.wa_put_secret('wa_bot_token_sha256', encode(extensions.digest(v_tok, 'sha256'), 'hex'));
  perform private.wa_put_secret('wa_server_seen', null);
  return jsonb_build_object('ok', true, 'command',
    'curl -fsSL https://raw.githubusercontent.com/sagar2923-siri/sagar-store/main/whatsapp-bot/server/install.sh | SG_TOKEN=' || v_tok || ' bash');
end $$;

-- n8n: read the keys (bot token required)
create or replace function public.wa_bot_config()
returns jsonb language plpgsql security definer set search_path = '' as $$
begin
  if not private.wa_bot_ok() then raise exception 'not allowed' using errcode = '42501'; end if;
  if coalesce(private.wa_secret('wa_server_seen'), '') = ''
     or (select updated_at from private.sg_secrets where name = 'wa_server_seen') < now() - interval '10 minutes' then
    perform private.wa_put_secret('wa_server_seen', 'yes');
  end if;
  return jsonb_build_object(
    'anthropic_key',   coalesce(private.wa_secret('anthropic_api_key'), ''),
    'ycloud_key',      coalesce(private.wa_secret('wa_ycloud_key'), ''),
    'telegram_token',  coalesce(private.wa_secret('wa_telegram_token'), ''),
    'telegram_secret', coalesce(private.wa_secret('wa_telegram_secret'), ''));
end $$;

-- Telegram /start <code>: links the owner's Telegram (the code comes from the owner page link)
create or replace function public.wa_set_telegram(p_chat text, p_name text, p_code text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare s public.wa_settings%rowtype; v_code text := private.wa_secret('wa_tg_link_code');
begin
  if not private.wa_bot_ok() then raise exception 'not allowed' using errcode = '42501'; end if;
  select * into s from public.wa_settings where id = 1 for update;
  if s.telegram_chat_id = p_chat then
    return jsonb_build_object('ok', true, 'msg', '✅ Already connected.');
  end if;
  if v_code is null or coalesce(p_code, '') <> v_code then
    return jsonb_build_object('ok', false, 'msg', 'This bot is for the shop owner only. Use the "Open Telegram" button on the WhatsApp Leads page.');
  end if;
  update public.wa_settings set telegram_chat_id = p_chat, telegram_name = left(p_name, 80), updated_at = now() where id = 1;
  return jsonb_build_object('ok', true, 'msg', '✅ Connected. WhatsApp alerts will now come here.');
end $$;

-- Owner page status (also reads the answers of the web calls)
create or replace function public.wa_admin_bot_status()
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v_user text;
begin
  if not private.is_sg_admin() then raise exception 'not allowed' using errcode = '42501'; end if;
  perform private.wa_collect();
  v_user := private.wa_secret('wa_tg_username');
  return jsonb_build_object(
    'token_set', private.wa_secret('wa_bot_token_sha256') is not null,
    'webhook_secret_set', private.wa_secret('wa_ycloud_webhook_secret') is not null,
    'token_updated', (select to_char(updated_at at time zone 'Asia/Kolkata', 'DD Mon YYYY HH24:MI')
                        from private.sg_secrets where name = 'wa_bot_token_sha256'),
    'server_seen', (select to_char(updated_at at time zone 'Asia/Kolkata', 'DD Mon HH24:MI')
                        from private.sg_secrets where name = 'wa_server_seen'),
    'anthropic_set', private.wa_secret('anthropic_api_key') is not null,
    'ycloud_set', private.wa_secret('wa_ycloud_key') is not null,
    'telegram_set', private.wa_secret('wa_telegram_token') is not null,
    'telegram_linked', (select telegram_chat_id is not null from public.wa_settings where id = 1),
    'telegram_name', (select telegram_name from public.wa_settings where id = 1),
    'telegram_link', case when v_user is not null and private.wa_secret('wa_tg_link_code') is not null
                       then 'https://t.me/' || v_user || '?start=' || private.wa_secret('wa_tg_link_code') end,
    'st_anthropic', private.wa_secret('wa_status_anthropic')::jsonb,
    'st_telegram', private.wa_secret('wa_status_telegram')::jsonb,
    'st_ycloud', private.wa_secret('wa_status_ycloud')::jsonb,
    'last_message', (select to_char(max(created_at) at time zone 'Asia/Kolkata', 'FMDD Mon, FMHH12:MI AM') from public.wa_messages),
    'messages_today', (select count(*) from public.wa_messages
                        where created_at >= date_trunc('day', now() at time zone 'Asia/Kolkata') at time zone 'Asia/Kolkata'));
end $$;

do $$
declare f text;
begin
  foreach f in array array['wa_secret(text)','wa_put_secret(text,text)','wa_has_net()','wa_n8n_url()','wa_log(text,boolean,text)',
                           'wa_connect(text,boolean)','wa_collect()'] loop
    execute format('revoke all on function private.%s from public, anon, authenticated', f);
  end loop;
  foreach f in array array['wa_bot_config()','wa_set_telegram(text,text,text)'] loop
    execute format('revoke all on function public.%s from public', f);
    execute format('grant execute on function public.%s to anon, authenticated', f);
  end loop;
  foreach f in array array['wa_admin_set_keys(jsonb)','wa_admin_reconnect()','wa_admin_server_command()','wa_admin_bot_status()'] loop
    execute format('revoke all on function public.%s from public, anon', f);
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
end $$;

-- =====================================================================
-- 14. Google review request
--   When a chat is marked BOUGHT (by the owner, or matched to a website order)
--   and the customer wrote in the last ~23 hours (free WhatsApp service window),
--   send the review link once per customer. Outside the window nothing is sent
--   (the owner can still use the one-tap button on the page / admin order).
-- =====================================================================
alter table public.wa_settings add column if not exists review_auto boolean not null default true;
alter table public.wa_settings add column if not exists review_url text default 'https://g.page/r/CUC4F-4oWqU6EBE/review';
alter table public.wa_settings add column if not exists review_text text not null default
  'Thank you for shopping at Sagar Garments 🙏' || chr(10) ||
  'If you liked our products and service, please give us a quick review on Google. It helps us a lot:';
alter table public.wa_customers add column if not exists review_sent_at timestamptz;
alter table public.wa_customers add column if not exists review_note text;

create or replace function private.wa_review_send(p_conversation uuid)
returns text language plpgsql security definer set search_path = '' as $$
declare s public.wa_settings%rowtype; cv public.wa_conversations%rowtype; c public.wa_customers%rowtype;
        v_key text; v_last_in timestamptz; v_body text; v_req bigint;
begin
  select * into s from public.wa_settings where id = 1;
  if not s.review_auto or not s.bot_enabled or coalesce(trim(s.review_url),'') !~ '^https://' then return 'off'; end if;
  select * into cv from public.wa_conversations where id = p_conversation;
  if not found then return 'no chat'; end if;
  select * into c from public.wa_customers where id = cv.customer_id;
  if c.review_sent_at is not null then return 'already sent'; end if;
  if exists (select 1 from public.wa_ignore i where right(i.phone,10) = right(c.phone,10)) then return 'blocked number'; end if;
  select max(created_at) into v_last_in from public.wa_messages
   where customer_id = c.id and direction = 'in';
  if v_last_in is null or v_last_in < now() - interval '23 hours' then
    update public.wa_customers set review_note = 'Not sent: customer last wrote more than 23 hours ago' where id = c.id;
    return 'outside 24h';
  end if;
  v_key := private.wa_secret('wa_ycloud_key');
  if v_key is null or not private.wa_has_net() then return 'not connected'; end if;
  v_body := s.review_text || chr(10) || trim(s.review_url);
  v_req := net.http_post(url := 'https://api.ycloud.com/v2/whatsapp/messages/sendDirectly',
    body := jsonb_build_object('from', '+' || s.business_phone, 'to', '+' || c.phone,
                               'type', 'text', 'text', jsonb_build_object('body', v_body)),
    headers := jsonb_build_object('Content-Type', 'application/json', 'X-API-Key', v_key),
    timeout_milliseconds := 30000);
  -- the send is asynchronous: mark it as "sending" and record it only once WhatsApp accepted it
  -- (private.wa_review_check, run from wa_collect / wa_prepare)
  update public.wa_customers set review_sent_at = now(), review_note = 'Sending (request ' || v_req || ')' where id = c.id;
  return 'sending';
end $$;

create or replace function private.wa_review_check()
returns void language plpgsql security definer set search_path = '' as $$
declare r record; v_resp record; v_cv uuid; s public.wa_settings%rowtype;
begin
  select * into s from public.wa_settings where id = 1;
  for r in select id, review_note, review_sent_at from public.wa_customers
            where review_note like 'Sending (request %)' loop
    select status_code, content, error_msg into v_resp from net._http_response
     where id = substring(r.review_note from 'request ([0-9]+)')::bigint;
    if not found then
      if r.review_sent_at < now() - interval '2 hours' then
        update public.wa_customers set review_sent_at = null, review_note = 'Not sent: no answer from WhatsApp' where id = r.id;
      end if;
      continue;
    end if;
    if v_resp.status_code between 200 and 299 then
      select id into v_cv from public.wa_conversations where customer_id = r.id order by last_message_at desc nulls last limit 1;
      update public.wa_customers set review_note = 'Review link sent automatically' where id = r.id;
      if v_cv is not null then
        insert into public.wa_messages (conversation_id, customer_id, direction, sender, text, wa_message_id)
        values (v_cv, r.id, 'out', 'bot', s.review_text || chr(10) || trim(s.review_url),
                coalesce((v_resp.content::jsonb)->>'wamid', (v_resp.content::jsonb)->>'id', 'review-' || gen_random_uuid()))
        on conflict do nothing;
      end if;
    else
      update public.wa_customers set review_sent_at = null,
             review_note = left('Not sent: WhatsApp API error ' || coalesce(v_resp.status_code::text, '') || ' ' ||
                                coalesce(substring(v_resp.content from '"code":"([A-Z_]+)"'), v_resp.error_msg, ''), 200)
       where id = r.id;
    end if;
  end loop;
end $$;
revoke all on function private.wa_review_check() from public, anon, authenticated;

-- one-time cleanup: a review message was recorded as sent on 25-12 although WhatsApp refused it (number not registered)
do $fix$
declare r record;
begin
  for r in select m.id, m.customer_id from public.wa_messages m
            where m.wa_message_id like 'review-%' and m.created_at < '2026-12-26'::timestamptz loop
    delete from public.wa_messages where id = r.id;
    update public.wa_customers set review_sent_at = null,
           review_note = 'Not sent: WhatsApp number not yet registered for sending (25-12)' where id = r.customer_id;
  end loop;
end $fix$;

create or replace function private.wa_review_trigger()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  begin
    perform private.wa_review_send(new.id);
  exception when others then
    raise warning 'wa_review_send failed: %', sqlerrm;   -- never block the status change
  end;
  return new;
end $$;

drop trigger if exists wa_review_on_bought on public.wa_conversations;
create trigger wa_review_on_bought after update of status on public.wa_conversations
  for each row when (new.status = 'bought' and old.status is distinct from 'bought')
  execute function private.wa_review_trigger();

-- Owner marks the review as asked by hand (one-tap WhatsApp button)
create or replace function public.wa_admin_review_asked(p_customer uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
begin
  if not private.is_sg_admin() then raise exception 'not allowed' using errcode = '42501'; end if;
  update public.wa_customers set review_sent_at = coalesce(review_sent_at, now()),
         review_note = 'Review link sent by owner' where id = p_customer;
  return jsonb_build_object('ok', true);
end $$;

revoke all on function private.wa_review_send(uuid) from public, anon, authenticated;
revoke all on function private.wa_review_trigger() from public, anon, authenticated;
revoke all on function public.wa_admin_review_asked(uuid) from public, anon;
grant execute on function public.wa_admin_review_asked(uuid) to authenticated;

-- Done. Next: open https://sagargarments.in/whatsapp.html > Settings > "Connect" card.


-- 15. (22-12) Owner page: website orders of a WhatsApp customer
create or replace function public.wa_admin_site_orders(p_phone text)
returns int language plpgsql stable security definer set search_path = '' as $$
begin
  if not private.is_sg_admin() then raise exception 'not allowed' using errcode = '42501'; end if;
  return private.wa_site_orders(private.wa_digits(p_phone));
end $$;
revoke all on function public.wa_admin_site_orders(text) from public, anon;
grant execute on function public.wa_admin_site_orders(text) to authenticated;

-- fill names / cities for customers already in the list
do $$ declare r record; begin
  for r in select id from public.wa_customers where name is null or city is null loop
    perform private.wa_fill_customer(r.id);
  end loop;
end $$;

-- ---------------------------------------------------------------------
-- 16. (25-12) New owner page
-- ---------------------------------------------------------------------
-- Owner replied from the WhatsApp app and says so on the page (app replies are not
-- reported to us). p_seen = newest customer message the owner had on screen: if the
-- customer wrote again after that, the chat stays in the waiting list.
create or replace function public.wa_admin_replied(p_conversation uuid, p_seen timestamptz, p_followup boolean default false)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare cv public.wa_conversations%rowtype; v_drafts jsonb;
begin
  if not private.is_sg_admin() then raise exception 'not allowed' using errcode = '42501'; end if;
  select * into cv from public.wa_conversations where id = p_conversation for update;
  if not found then return jsonb_build_object('ok', false, 'msg', 'Chat not found'); end if;
  if cv.last_in_at > p_seen + interval '1 second' then
    return jsonb_build_object('ok', false, 'newer', true, 'msg', 'The customer has sent a new message');
  end if;
  with u as (update public.wa_drafts set status = 'superseded'
              where conversation_id = cv.id and status = 'pending' returning id)
  select coalesce(jsonb_agg(id), '[]'::jsonb) into v_drafts from u;
  update public.wa_conversations
     set last_out_at = now(), owner_last_at = now(), needs_human = false,
         followed_up_at = case when p_followup then now() else followed_up_at end,
         status = case when status = 'cold' then 'warm' else status end
   where id = cv.id;
  return jsonb_build_object('ok', true, 'undo', jsonb_build_object('last_out_at', cv.last_out_at, 'owner_last_at', cv.owner_last_at,
           'needs_human', cv.needs_human, 'followed_up_at', cv.followed_up_at, 'status', cv.status, 'drafts', v_drafts));
end $$;

-- Undo of the above (wrong tap)
create or replace function public.wa_admin_replied_undo(p_conversation uuid, p_undo jsonb)
returns jsonb language plpgsql security definer set search_path = '' as $$
begin
  if not private.is_sg_admin() then raise exception 'not allowed' using errcode = '42501'; end if;
  update public.wa_conversations
     set last_out_at = (p_undo->>'last_out_at')::timestamptz, owner_last_at = (p_undo->>'owner_last_at')::timestamptz,
         needs_human = coalesce((p_undo->>'needs_human')::boolean, false),
         followed_up_at = (p_undo->>'followed_up_at')::timestamptz, status = coalesce(p_undo->>'status', status)
   where id = p_conversation;
  -- a newer draft written meanwhile wins
  if not exists (select 1 from public.wa_drafts where conversation_id = p_conversation and status = 'pending') then
    update public.wa_drafts set status = 'pending'
     where conversation_id = p_conversation and status = 'superseded'
       and id in (select x::uuid from jsonb_array_elements_text(coalesce(p_undo->'drafts', '[]'::jsonb)) x);
  end if;
  return jsonb_build_object('ok', true);
end $$;
revoke all on function public.wa_admin_replied(uuid, timestamptz, boolean) from public, anon;
revoke all on function public.wa_admin_replied_undo(uuid, jsonb) from public, anon;
grant execute on function public.wa_admin_replied(uuid, timestamptz, boolean) to authenticated;
grant execute on function public.wa_admin_replied_undo(uuid, jsonb) to authenticated;

-- Notes for the owner are always English, even if the AI slips into another script.
create or replace function private.wa_english(p_text text, p_intent text)
returns text language plpgsql immutable set search_path = '' as $$
declare v text;
begin
  if p_text is null or p_text !~ '[\u0600-\u06FF\u0900-\u0DFF]' then return p_text; end if;
  -- mostly English with a few other words: keep the English part
  v := trim(both ' ·,;:-–"''' from regexp_replace(regexp_replace(p_text, '[\u0600-\u06FF\u0900-\u0DFF\u200C\u200D]+', '', 'g'), '\s{2,}', ' ', 'g'));
  if (select count(*) from regexp_matches(v, '[A-Za-z]{2,}', 'g')) >= 4 then return v; end if;
  return case coalesce(p_intent, '')
    when 'pay' then 'About a payment. Please read the chat.'
    when 'complaint' then 'Complaint or return. Please read the chat.'
    when 'buy' then 'Wants to order. Please read the chat.'
    when 'price' then 'Asked about price or stock. Please read the chat.'
    when 'size' then 'Asked about a size. Please read the chat.'
    else 'Please read the chat and reply.' end;
end $$;
create or replace function private.wa_english_trigger()
returns trigger language plpgsql set search_path = '' as $$
begin
  new.handover_reason := private.wa_english(new.handover_reason, new.last_intent);
  new.summary_kannada := private.wa_english(new.summary_kannada, new.last_intent);
  return new;
end $$;
revoke all on function private.wa_english(text, text) from public, anon, authenticated;
revoke all on function private.wa_english_trigger() from public, anon, authenticated;
drop trigger if exists wa_english_notes on public.wa_conversations;
create trigger wa_english_notes before insert or update of handover_reason, summary_kannada on public.wa_conversations
  for each row execute function private.wa_english_trigger();
update public.wa_conversations set handover_reason = handover_reason
 where coalesce(handover_reason, '') || coalesce(summary_kannada, '') ~ '[\u0600-\u06FF\u0900-\u0DFF]';
