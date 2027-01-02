-- VIP customers (2027-01-02): regular shop customers, what they bought, who to message.
-- Only adds things; safe to run again. Sends nothing. Owner only (is_sg_admin).

alter table public.wa_customers add column if not exists vip boolean not null default false;
alter table public.wa_customers add column if not exists vip_ok boolean not null default false;   -- said yes to WhatsApp messages
alter table public.wa_customers add column if not exists vip_size text;                           -- 'XL, 34, UK 8'
alter table public.wa_customers add column if not exists vip_bulk boolean not null default false; -- buys in bulk (wholesale)
alter table public.wa_customers add column if not exists vip_lang text not null default 'kn';
alter table public.wa_customers add column if not exists vip_said_at timestamptz;                  -- owner's last VIP message
alter table public.wa_customers add column if not exists vip_said_what text;
alter table public.wa_customers add column if not exists vip_later timestamptz;                    -- "Later" was tapped: hide until then

-- what was bought in a sale recorded from a chat
alter table public.wa_orders add column if not exists types text[] not null default '{}';
alter table public.wa_orders add column if not exists brands text[] not null default '{}';
alter table public.wa_orders add column if not exists items text;

-- Visits to the shop. Kept apart from wa_orders, so WhatsApp reports, chat status and the
-- automatic Google review message are not touched by a shop bill.
create table if not exists public.wa_visits (
  id          uuid primary key default gen_random_uuid(),
  customer_id uuid not null references public.wa_customers(id) on delete cascade,
  visited_on  date not null default (now() at time zone 'Asia/Kolkata')::date,
  amount      numeric check (amount is null or amount >= 0),
  types       text[] not null default '{}',
  brands      text[] not null default '{}',
  items       text,
  created_at  timestamptz not null default now()
);
alter table public.wa_visits add column if not exists bill_no text;
-- the same bill is never saved twice (numbers can start again in a new year, so with the date)
create unique index if not exists wa_visits_bill_idx on public.wa_visits (upper(bill_no), visited_on) where bill_no is not null;
create index if not exists wa_visits_customer_idx on public.wa_visits (customer_id, visited_on desc);
alter table public.wa_visits enable row level security;
drop policy if exists wa_visits_admin_all on public.wa_visits;
create policy wa_visits_admin_all on public.wa_visits for all to authenticated
  using ((select private.is_sg_admin())) with check ((select private.is_sg_admin()));
revoke all on public.wa_visits from anon;
grant select, insert, update, delete on public.wa_visits to authenticated;

-- Website category + name -> the simple type used on the VIP page
create or replace function private.wa_type(p_category text, p_name text)
returns text language sql immutable set search_path = '' as $$
  select case
    when x ~ 'rain ?(suit|coat|wear|jacket)' and coalesce(p_category,'') !~* 'jackets' then 'Rainwear'
    when coalesce(p_name,'') ~* 'rain' then 'Rainwear'
    when x ~ 'track|jogger' then 'Track pants'
    when x ~ 'short' and x !~ 'short sleeve' then 'Shorts'
    when x ~ 'jacket|hoodie|sweat|winter' then 'Jackets'
    when x ~ 't-? ?shirt|polo' then 'T-Shirts'
    when x ~ 'shirt' then 'Shirts'
    when x ~ 'jean|denim' then 'Jeans'
    when x ~ 'pant|trouser' then 'Pants'
    when x ~ 'foot|sandal|shoe|slipper' then 'Footwear'
    else 'Other' end
  from (select lower(coalesce(p_category,'') || ' ' || coalesce(p_name,'')) x) t
$$;
revoke all on function private.wa_type(text, text) from public, anon, authenticated;

-- Everything the VIP page needs, in one call
create or replace function public.wa_admin_vip()
returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  if not private.is_sg_admin() then raise exception 'not allowed' using errcode = '42501'; end if;
  return jsonb_build_object(
    'customers', (select coalesce(jsonb_agg(jsonb_build_object(
        'id', c.id, 'phone', c.phone, 'who', coalesce(c.name, c.wa_profile_name), 'notes', c.notes, 'ok', c.vip_ok, 'lang', c.vip_lang, 'size', c.vip_size, 'bulk', c.vip_bulk,
        'said_at', c.vip_said_at, 'said_what', c.vip_said_what, 'later', c.vip_later,
        'chat', (select v.id from public.wa_conversations v where v.customer_id = c.id order by v.last_message_at desc limit 1),
        'buys', (select coalesce(jsonb_agg(to_jsonb(b) order by b.at desc, b.id), '[]'::jsonb) from (
            select 'shop' src, w.id::text id, w.amount, (w.visited_on + time '12:00') at time zone 'Asia/Kolkata' at, w.types, w.brands, w.items, w.bill_no bill
              from public.wa_visits w where w.customer_id = c.id
            union all
            select 'chat', o.id::text, o.amount, o.created_at, o.types, o.brands, o.items, o.invoice_no
              from public.wa_orders o where o.customer_id = c.id and o.sg_order_id is null and o.status not in ('cancelled','returned')
            union all
            select 'web', s.id, s.total_amount, s.created_at,
                   coalesce(array_agg(distinct private.wa_type(p.category, coalesce(p.name, i->>'name'))) filter (where i is not null), '{}'),
                   coalesce(array_agg(distinct trim(p.brand)) filter (where trim(p.brand) <> ''), '{}'),
                   string_agg(concat_ws(', ', i->>'name', nullif(i->>'variant', '')) || case when i->>'qty' <> '1' then ' x' || (i->>'qty') else '' end, '; '), null
              from public.sg_orders s
              left join lateral jsonb_array_elements(case when jsonb_typeof(s.items_json) = 'array' then s.items_json else '[]'::jsonb end) i on true
              left join public.sg_products p on p.id = i->>'id'
             where right(regexp_replace(coalesce(s.phone, ''), '\D', '', 'g'), 10) = right(c.phone, 10)
               and coalesce(s.status, '') !~* 'cancel|expired|reject|return'
               and (s.payment_verified or upper(s.payment_method) = 'COD')
             group by s.id) b))), '[]'::jsonb)
      from public.wa_customers c where c.vip),
    'products', (select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'name', p.name, 'price', p.price,
                    'type', private.wa_type(p.category, p.name), 'brand', nullif(trim(p.brand), ''),
                    'sizes', private.wa_stock(p.id, null, null)->'sizes_in_stock') order by p.created_at desc), '[]'::jsonb)
                   from public.sg_products p where coalesce(p.stock, 0) > 0));
end $$;
revoke all on function public.wa_admin_vip() from public, anon;
grant execute on function public.wa_admin_vip() to authenticated;
