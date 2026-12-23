-- Sagar Garments: Return (money back) and Exchange (other size) requests.
-- Safe to run more than once. Adds two tables, a few columns and functions only; no existing data is changed or deleted.
-- Settings live in sg_settings.design_json:
--   returns       {ret_on, ret_days, exc_on, exc_days, address}
--   exchange_only [product ids]   (clearance products are always exchange only)

create table if not exists public.sg_returns (
  id text primary key,
  order_id text not null references public.sg_orders(id) on delete cascade,
  item_no integer not null,                 -- position in the order's items_json
  auth_user_id uuid,
  customer_name text, phone text,
  kind text not null check (kind in ('return', 'exchange')),
  reason text not null check (reason in ('size', 'dislike', 'damaged', 'wrong')),
  note text,
  item jsonb not null,                      -- copy of the ordered item (id, sku, name, variant, price, img)
  qty integer not null check (qty > 0),
  new_sku text, new_variant text,           -- exchange: the size to send
  status text not null default 'Requested'
    check (status in ('Requested', 'Approved', 'Sent', 'Received', 'Done', 'Rejected', 'Cancelled')),
  shop_pays_post boolean not null default false,
  post_amount numeric, post_tracking text, post_paid_at timestamptz,
  upi_id text,
  pay_method text, refund_amount numeric, refund_status text, refund_id text, refund_note text, refund_try_at timestamptz,
  held boolean not null default false,      -- exchange size is taken out of stock for this customer
  restocked boolean not null default false,
  new_tracking text, shop_note text,
  photo_count integer not null default 0,
  created_at timestamptz not null default now(),
  approved_at timestamptz, sent_at timestamptz, received_at timestamptz, closed_at timestamptz
);
-- Added 23-12-2026: the shop checks the item first (inspected_at), then sends the money or the new size.
alter table public.sg_returns add column if not exists inspected_at timestamptz;
alter table public.sg_returns add column if not exists refund_method text;
alter table public.sg_returns add column if not exists inspect_note text;   -- what the shop saw when checking the item
alter table public.sg_returns add column if not exists by_shop boolean not null default false;   -- entered by the owner (phone / WhatsApp request)
create index if not exists sg_returns_order_idx on public.sg_returns(order_id);
create index if not exists sg_returns_status_idx on public.sg_returns(status);

create table if not exists public.sg_return_photos (
  id bigint generated always as identity primary key,
  return_id text not null references public.sg_returns(id) on delete cascade,
  kind text not null check (kind in ('item', 'receipt')),
  data text not null,
  created_at timestamptz not null default now()
);
create index if not exists sg_return_photos_idx on public.sg_return_photos(return_id);

alter table public.sg_returns enable row level security;
alter table public.sg_return_photos enable row level security;
revoke all on public.sg_returns, public.sg_return_photos from anon, authenticated;
grant select on public.sg_returns, public.sg_return_photos to authenticated;

-- Everyone reads only their own requests; the owner reads all. All writing goes through the functions below.
drop policy if exists sg_returns_read on public.sg_returns;
create policy sg_returns_read on public.sg_returns for select to authenticated using (
  (select private.is_sg_admin()) or auth_user_id = (select auth.uid())
  or (coalesce(phone, '') <> '' and right(phone, 10) = right(coalesce((select auth.jwt()) ->> 'phone', ''), 10)));
drop policy if exists sg_return_photos_admin on public.sg_return_photos;
create policy sg_return_photos_admin on public.sg_return_photos for select to authenticated using ((select private.is_sg_admin()));

-- Adds (or takes, when p_delta is negative) stock of one size. Returns false when there is not enough.
create or replace function private.sg_stock_move(p_product text, p_sku text, p_variant text, p_delta integer)
returns boolean language plpgsql security definer set search_path = '' as $fn$
declare p record; vs jsonb; idx integer := null; i integer; have integer;
begin
  select * into p from public.sg_products where id = p_product for update;
  if not found then return false; end if;
  vs := case when coalesce(trim(p.variants_json), '') like '[%' then p.variants_json::jsonb else '[]'::jsonb end;
  if jsonb_array_length(vs) = 0 then
    if coalesce(p.stock, 0) + p_delta < 0 then return false; end if;
    update public.sg_products set stock = coalesce(stock, 0) + p_delta where id = p_product;
    return true;
  end if;
  for i in 0 .. jsonb_array_length(vs) - 1 loop
    if coalesce(p_sku, '') <> '' and lower(coalesce(vs->i->>'sku', '')) = lower(p_sku) then idx := i; exit; end if;
  end loop;
  if idx is null then
    for i in 0 .. jsonb_array_length(vs) - 1 loop
      if lower(coalesce(vs->i->>'color', '') || ' / ' || coalesce(vs->i->>'size', '')) = lower(coalesce(p_variant, '')) then idx := i; exit; end if;
    end loop;
  end if;
  if idx is null then return false; end if;
  have := greatest(0, coalesce((vs->idx->>'stock')::integer, 0));
  if have + p_delta < 0 then return false; end if;
  vs := jsonb_set(vs, array[idx::text, 'stock'], to_jsonb(have + p_delta), true);
  update public.sg_products set variants_json = vs::text,
    stock = (select coalesce(sum(coalesce((z->>'stock')::integer, 0)), 0) from jsonb_array_elements(vs) z) where id = p_product;
  return true;
end $fn$;

create or replace function private.sg_return_photo_ok(p text)
returns boolean language sql immutable set search_path = '' as $fn$
  select coalesce(p ~ '^data:image/(jpeg|webp|png);base64,[A-Za-z0-9+/=]+$' and length(p) <= 600000, false);
$fn$;

-- New request, used by the customer (p_owner false) and by the owner for phone / WhatsApp requests (p_owner true).
-- The owner may go past the day limits, On/Off, the exchange-only rule, photo and UPI. Stock, price and duplicate rules are the same.
create or replace function private.sg_return_new(p_owner boolean, p_order_id text, p_item_no integer, p_qty integer, p_kind text, p_reason text,
  p_note text, p_new_sku text, p_upi text, p_photos jsonb)
returns jsonb language plpgsql security definer set search_path = '' as $fn$
declare
  o record; it jsonb; d jsonb; cfg jsonb; prod record; vs jsonb; v jsonb; nv jsonb; ov jsonb;
  fault boolean := p_reason in ('damaged', 'wrong');
  only_exc boolean; used integer; v_id text; paid numeric; lines numeric; line numeric; amt numeric; n integer;
  my10 text := right(regexp_replace(coalesce(auth.jwt() ->> 'phone', ''), '[^0-9]', '', 'g'), 10);
  v_upi text := nullif(trim(coalesce(p_upi, '')), ''); same_ok boolean := false;
begin
  if auth.uid() is null then return jsonb_build_object('ok', false, 'message', 'Please login again with OTP.'); end if;
  select * into o from public.sg_orders where id = upper(coalesce(p_order_id, '')) for update;
  if not found or not (p_owner or o.auth_user_id = auth.uid() or (my10 <> '' and right(regexp_replace(coalesce(o.phone, ''), '[^0-9]', '', 'g'), 10) = my10)) then
    return jsonb_build_object('ok', false, 'message', 'Order not found.');
  end if;
  if o.status <> 'Delivered' or (o.delivered_at is null and not p_owner) then return jsonb_build_object('ok', false, 'message', 'You can ask for this after the order is delivered.'); end if;
  if p_kind not in ('return', 'exchange') or p_reason not in ('size', 'dislike', 'damaged', 'wrong') then return jsonb_build_object('ok', false, 'message', 'Please choose a reason.'); end if;
  it := case when p_item_no >= 0 and jsonb_typeof(o.items_json) = 'array' then o.items_json -> p_item_no end;
  if it is null then return jsonb_build_object('ok', false, 'message', 'Please choose an item.'); end if;

  select design_json into d from public.sg_settings order by id limit 1;
  cfg := case when jsonb_typeof(d->'returns') = 'object' then d->'returns' else '{}'::jsonb end;
  only_exc := coalesce(d->'clearance', '[]'::jsonb) ? (it->>'id') or coalesce(d->'exchange_only', '[]'::jsonb) ? (it->>'id');

  select * into prod from public.sg_products where id = it->>'id';
  vs := case when prod.id is not null and coalesce(trim(prod.variants_json), '') like '[%' then prod.variants_json::jsonb else '[]'::jsonb end;
  select z into ov from jsonb_array_elements(vs) z where lower(coalesce(z->>'sku', '')) = lower(coalesce(it->>'sku', '')) and coalesce(it->>'sku', '') <> '' limit 1;
  n := coalesce((it->>'qty')::integer, 1);
  if p_qty is null or p_qty < 1 or p_qty > n then return jsonb_build_object('ok', false, 'message', 'Please check the quantity.'); end if;
  same_ok := case when jsonb_array_length(vs) > 0 then coalesce((ov->>'stock')::integer, 0) >= p_qty else coalesce(prod.stock, 0) >= p_qty end;

  if p_owner then null;
  elsif fault then
    -- The shop's own mistake: allowed even when Return / Exchange is off or the item is exchange only.
    if now() > o.delivered_at + interval '48 hours' then return jsonb_build_object('ok', false, 'message', 'Damaged or wrong items must be reported within 48 hours of delivery. Please contact us on WhatsApp.'); end if;
    if jsonb_typeof(p_photos) <> 'array' or jsonb_array_length(p_photos) = 0 then return jsonb_build_object('ok', false, 'message', 'Please add a photo of the item.'); end if;
    if p_kind = 'return' and same_ok and (only_exc or not coalesce((cfg->>'ret_on')::boolean, false)) then
      return jsonb_build_object('ok', false, 'message', 'We will send you the correct item. Please choose Exchange.');
    end if;
  elsif p_kind = 'return' then
    if not coalesce((cfg->>'ret_on')::boolean, false) then return jsonb_build_object('ok', false, 'message', 'Returns are not available now.'); end if;
    if only_exc then return jsonb_build_object('ok', false, 'message', 'This is an offer item. Only exchange is available.'); end if;
    if now() > o.delivered_at + make_interval(days => least(30, greatest(1, coalesce((cfg->>'ret_days')::integer, 7)))) then return jsonb_build_object('ok', false, 'message', 'The return time for this order is over.'); end if;
  else
    if not coalesce((cfg->>'exc_on')::boolean, false) then return jsonb_build_object('ok', false, 'message', 'Exchange is not available now.'); end if;
    if now() > o.delivered_at + make_interval(days => least(30, greatest(1, coalesce((cfg->>'exc_days')::integer, 7)))) then return jsonb_build_object('ok', false, 'message', 'The exchange time for this order is over.'); end if;
  end if;

  select coalesce(sum(qty), 0) into used from public.sg_returns where order_id = o.id and item_no = p_item_no and status not in ('Rejected', 'Cancelled');
  if used + p_qty > n then return jsonb_build_object('ok', false, 'message', 'You already have a request for this item.'); end if;
  if (select count(*) from public.sg_returns where order_id = o.id) >= 20 then return jsonb_build_object('ok', false, 'message', 'Too many requests. Please contact us on WhatsApp.'); end if;

  if p_kind = 'exchange' then
    if prod.id is null then return jsonb_build_object('ok', false, 'message', 'This product is no longer available. Please contact us on WhatsApp.'); end if;
    if jsonb_array_length(vs) > 0 then
      select z into nv from jsonb_array_elements(vs) z where lower(coalesce(z->>'sku', '')) = lower(coalesce(p_new_sku, '')) and coalesce(p_new_sku, '') <> '' limit 1;
      if nv is null then return jsonb_build_object('ok', false, 'message', 'Please choose the size you need.'); end if;
      if not fault and lower(nv->>'sku') = lower(coalesce(it->>'sku', '')) then return jsonb_build_object('ok', false, 'message', 'Please choose a different size.'); end if;
      if ov is not null and coalesce(nullif(nv->>'price', '')::numeric, prod.price) <> coalesce(nullif(ov->>'price', '')::numeric, prod.price) then
        return jsonb_build_object('ok', false, 'message', 'That size has a different price. Please contact us on WhatsApp.'); end if;
      if coalesce((nv->>'stock')::integer, 0) < p_qty then return jsonb_build_object('ok', false, 'message', 'Sorry, that size is sold out.'); end if;
    elsif not fault then return jsonb_build_object('ok', false, 'message', 'This product has no other size.');
    elsif not same_ok then return jsonb_build_object('ok', false, 'message', 'Sorry, this item is sold out. Please choose Return.');
    end if;
  else
    -- Money really paid for this item (coupon and offers shared out over the items).
    select coalesce(sum(coalesce((x->>'price')::numeric, 0) * coalesce((x->>'qty')::integer, 1)), 0) into lines from jsonb_array_elements(o.items_json) x;
    line := coalesce((it->>'price')::numeric, 0) * p_qty;
    paid := least(coalesce(o.total_amount, 0), lines);
    -- Our own mistake: the COD fee is given back too.
    if fault then paid := coalesce(o.total_amount, 0); end if;
    amt := case when lines > 0 then round(line / lines * paid) else 0 end;
    if amt <= 0 then return jsonb_build_object('ok', false, 'message', 'Please contact us on WhatsApp for this item.'); end if;
    if o.payment_method <> 'ONLINE' and v_upi is null and not p_owner then return jsonb_build_object('ok', false, 'message', 'Please enter your UPI ID for the refund.'); end if;
  end if;
  if v_upi is not null and v_upi !~ '^[A-Za-z0-9._-]{2,60}@[A-Za-z0-9.-]{2,40}$' then return jsonb_build_object('ok', false, 'message', 'Please check the UPI ID (example: name@okaxis).'); end if;
  if jsonb_typeof(p_photos) = 'array' then
    if jsonb_array_length(p_photos) > 3 then return jsonb_build_object('ok', false, 'message', 'Please add up to 3 photos.'); end if;
    if exists (select 1 from jsonb_array_elements_text(p_photos) x where not private.sg_return_photo_ok(x)) then return jsonb_build_object('ok', false, 'message', 'A photo could not be read. Please try another photo.'); end if;
  end if;

  v_id := (case when p_kind = 'return' then 'RET' else 'EXC' end) || upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 8));
  insert into public.sg_returns(id, order_id, item_no, auth_user_id, customer_name, phone, kind, reason, note, item, qty, new_sku, new_variant,
      shop_pays_post, upi_id, pay_method, refund_amount, photo_count, by_shop)
  values (v_id, o.id, p_item_no, o.auth_user_id, o.customer_name, o.phone, p_kind, p_reason, nullif(left(trim(coalesce(p_note, '')), 500), ''),
      it, p_qty, case when p_kind = 'exchange' then coalesce(nv->>'sku', it->>'sku') end,
      case when p_kind = 'exchange' then coalesce(nullif(concat_ws(' / ', nullif(nv->>'color', ''), nullif(nv->>'size', '')), ''), it->>'variant') end,
      p_kind = 'exchange' or fault, v_upi, o.payment_method, amt,
      case when jsonb_typeof(p_photos) = 'array' then jsonb_array_length(p_photos) else 0 end, p_owner);
  if jsonb_typeof(p_photos) = 'array' then
    insert into public.sg_return_photos(return_id, kind, data) select v_id, 'item', x from jsonb_array_elements_text(p_photos) x;
  end if;
  if not p_owner then perform private.sg_send_alert(case when p_kind = 'return' then 'New RETURN request' else 'New EXCHANGE request' end,
    o.id || ' - ' || coalesce(it->>'name', '') || case when p_kind = 'exchange' then ' -> ' || coalesce(nv->>'size', 'same item') else ' - Rs ' || round(amt)::text end, 'package', 4); end if;
  return jsonb_build_object('ok', true, 'id', v_id);
end $fn$;

create or replace function public.sg_return_create(p_order_id text, p_item_no integer, p_qty integer, p_kind text, p_reason text,
  p_note text, p_new_sku text, p_upi text, p_photos jsonb)
returns jsonb language sql security definer set search_path = '' as $fn$
  select private.sg_return_new(false, p_order_id, p_item_no, p_qty, p_kind, p_reason, p_note, p_new_sku, p_upi, p_photos);
$fn$;

create or replace function public.sg_return_create_owner(p_order_id text, p_item_no integer, p_qty integer, p_kind text, p_reason text,
  p_note text, p_new_sku text, p_upi text, p_photos jsonb)
returns jsonb language plpgsql security definer set search_path = '' as $fn$
begin
  if private.is_sg_admin() is not true then return jsonb_build_object('ok', false, 'message', 'Only the owner can do this.'); end if;
  return private.sg_return_new(true, p_order_id, p_item_no, p_qty, p_kind, p_reason, p_note, p_new_sku, p_upi, p_photos);
end $fn$;

-- Customer: "I dropped it at India Post".
create or replace function public.sg_return_posted(p_id text, p_tracking text, p_post_amount numeric, p_upi text, p_receipt text)
returns jsonb language plpgsql security definer set search_path = '' as $fn$
declare r record; t text := upper(regexp_replace(coalesce(p_tracking, ''), '[^A-Za-z0-9]', '', 'g')); v_upi text := nullif(trim(coalesce(p_upi, '')), '');
  my10 text := right(regexp_replace(coalesce(auth.jwt() ->> 'phone', ''), '[^0-9]', '', 'g'), 10);
begin
  if auth.uid() is null then return jsonb_build_object('ok', false, 'message', 'Please login again with OTP.'); end if;
  select * into r from public.sg_returns where id = p_id for update;
  if not found or not (r.auth_user_id = auth.uid() or (my10 <> '' and right(regexp_replace(coalesce(r.phone, ''), '[^0-9]', '', 'g'), 10) = my10)) then return jsonb_build_object('ok', false, 'message', 'Request not found.'); end if;
  if r.status <> 'Approved' then return jsonb_build_object('ok', false, 'message', 'This request is not waiting for a parcel.'); end if;
  if length(t) < 8 or length(t) > 20 then return jsonb_build_object('ok', false, 'message', 'Enter the tracking number from the India Post receipt.'); end if;
  if r.shop_pays_post then
    if p_post_amount is null or p_post_amount <= 0 or p_post_amount > 2000 then return jsonb_build_object('ok', false, 'message', 'Enter the postage you paid.'); end if;
    if not private.sg_return_photo_ok(p_receipt) then return jsonb_build_object('ok', false, 'message', 'Add a photo of the India Post receipt.'); end if;
    if coalesce(v_upi, r.upi_id) is null then return jsonb_build_object('ok', false, 'message', 'Enter your UPI ID. We send the postage there.'); end if;
  end if;
  if v_upi is not null and v_upi !~ '^[A-Za-z0-9._-]{2,60}@[A-Za-z0-9.-]{2,40}$' then return jsonb_build_object('ok', false, 'message', 'Please check the UPI ID (example: name@okaxis).'); end if;
  if private.sg_return_photo_ok(p_receipt) then insert into public.sg_return_photos(return_id, kind, data) values (r.id, 'receipt', p_receipt); end if;
  update public.sg_returns set status = 'Sent', sent_at = now(), post_tracking = t,
    post_amount = case when r.shop_pays_post then round(p_post_amount) end, upi_id = coalesce(v_upi, upi_id) where id = r.id;
  return jsonb_build_object('ok', true);
end $fn$;

-- Gives the kept exchange size back to stock (once).
create or replace function private.sg_return_unhold(p_id text)
returns void language plpgsql security definer set search_path = '' as $fn$
declare r record;
begin
  select * into r from public.sg_returns where id = p_id for update;
  if r.held then
    perform private.sg_stock_move(r.item->>'id', r.new_sku, r.new_variant, r.qty);
    update public.sg_returns set held = false where id = p_id;
  end if;
end $fn$;

-- Customer: cancel before posting.
create or replace function public.sg_return_cancel(p_id text)
returns jsonb language plpgsql security definer set search_path = '' as $fn$
declare r record; my10 text := right(regexp_replace(coalesce(auth.jwt() ->> 'phone', ''), '[^0-9]', '', 'g'), 10);
begin
  if auth.uid() is null then return jsonb_build_object('ok', false, 'message', 'Please login again with OTP.'); end if;
  select * into r from public.sg_returns where id = p_id for update;
  if not found or not (r.auth_user_id = auth.uid() or (my10 <> '' and right(regexp_replace(coalesce(r.phone, ''), '[^0-9]', '', 'g'), 10) = my10)) then return jsonb_build_object('ok', false, 'message', 'Request not found.'); end if;
  if r.status not in ('Requested', 'Approved') then return jsonb_build_object('ok', false, 'message', 'This request cannot be cancelled now.'); end if;
  perform private.sg_return_unhold(r.id);
  update public.sg_returns set status = 'Cancelled', closed_at = now() where id = r.id;
  return jsonb_build_object('ok', true);
end $fn$;

-- Owner: every step. p_do = approve / reject / received / inspect / not_ok / ship_new / refund_manual / postage_paid
create or replace function public.sg_return_admin(p_id text, p_do text, p_note text default null, p_restock boolean default true)
returns jsonb language plpgsql security definer set search_path = '' as $fn$
declare r record; v_note text := nullif(left(trim(coalesce(p_note, '')), 300), '');
begin
  if private.is_sg_admin() is not true then return jsonb_build_object('ok', false, 'message', 'Only the owner can do this.'); end if;
  select * into r from public.sg_returns where id = p_id for update;
  if not found then return jsonb_build_object('ok', false, 'message', 'Request not found.'); end if;

  if p_do = 'approve' then
    if r.status <> 'Requested' then return jsonb_build_object('ok', false, 'message', 'Already answered.'); end if;
    if r.kind = 'exchange' and not private.sg_stock_move(r.item->>'id', r.new_sku, r.new_variant, -r.qty) then
      return jsonb_build_object('ok', false, 'message', 'That size is sold out now. Reject it and ask the customer to choose another size.'); end if;
    update public.sg_returns set status = 'Approved', approved_at = now(), held = (r.kind = 'exchange'), shop_note = v_note where id = r.id;
  elsif p_do = 'reject' then
    if r.status not in ('Requested', 'Approved') then return jsonb_build_object('ok', false, 'message', 'The parcel is already on the way.'); end if;
    if v_note is null then return jsonb_build_object('ok', false, 'message', 'Choose a reason.'); end if;
    perform private.sg_return_unhold(r.id);
    update public.sg_returns set status = 'Rejected', shop_note = v_note, closed_at = now() where id = r.id;
  elsif p_do = 'received' then
    if r.status not in ('Approved', 'Sent') then return jsonb_build_object('ok', false, 'message', 'Not waiting for a parcel.'); end if;
    update public.sg_returns set status = 'Received', received_at = now() where id = r.id;
  elsif p_do = 'inspect' then
    -- The only place where a returned item goes back to stock: the owner checked it and said yes.
    if r.status <> 'Received' or r.inspected_at is not null then return jsonb_build_object('ok', false, 'message', 'Not possible now.'); end if;
    if p_restock is true and not r.restocked and not private.sg_stock_move(r.item->>'id', r.item->>'sku', r.item->>'variant', r.qty) then
      return jsonb_build_object('ok', false, 'message', 'This product or size is no longer in Products. Choose: do not add to stock.'); end if;
    update public.sg_returns set inspected_at = now(), inspect_note = v_note, restocked = (p_restock is true or r.restocked) where id = r.id;
  elsif p_do = 'not_ok' then
    if r.status <> 'Received' or r.inspected_at is not null or r.refund_status is not null then return jsonb_build_object('ok', false, 'message', 'Not possible now.'); end if;
    if v_note is null then return jsonb_build_object('ok', false, 'message', 'Write the reason.'); end if;
    perform private.sg_return_unhold(r.id);
    update public.sg_returns set status = 'Rejected', shop_note = v_note, closed_at = now() where id = r.id;
  elsif p_do = 'ship_new' then
    if r.kind <> 'exchange' or r.status <> 'Received' then return jsonb_build_object('ok', false, 'message', 'Not possible now.'); end if;
    if r.inspected_at is null then return jsonb_build_object('ok', false, 'message', 'Check the item first.'); end if;
    if v_note is null then return jsonb_build_object('ok', false, 'message', 'Enter the tracking number of the new parcel.'); end if;
    update public.sg_returns set status = 'Done', held = false, new_tracking = upper(v_note), closed_at = now() where id = r.id;
  elsif p_do = 'refund_manual' then
    if r.kind <> 'return' or r.status <> 'Received' or r.pay_method = 'ONLINE' then return jsonb_build_object('ok', false, 'message', 'Not possible now.'); end if;
    if r.inspected_at is null then return jsonb_build_object('ok', false, 'message', 'Check the item first.'); end if;
    update public.sg_returns set status = 'Done', refund_status = 'manual', refund_method = coalesce(v_note, 'UPI'), closed_at = now() where id = r.id;
  elsif p_do = 'postage_paid' then
    if not r.shop_pays_post or r.post_amount is null or r.post_paid_at is not null then return jsonb_build_object('ok', false, 'message', 'No postage to pay.'); end if;
    update public.sg_returns set post_paid_at = now() where id = r.id;
  else return jsonb_build_object('ok', false, 'message', 'Unknown step.');
  end if;
  return jsonb_build_object('ok', true);
end $fn$;

-- Payment server only: starts an online refund (only after the item was checked). Locks the request and says how much to refund.
-- p_restock is not used any more: stock changes only in the 'inspect' step.
create or replace function public.sg_return_refund_svc(p_id text, p_restock boolean)
returns jsonb language plpgsql security definer set search_path = '' as $fn$
declare r record; o record; others numeric;
begin
  select * into r from public.sg_returns where id = p_id for update;
  if not found then return jsonb_build_object('ok', false, 'message', 'Request not found.'); end if;
  if r.kind <> 'return' or r.pay_method <> 'ONLINE' then return jsonb_build_object('ok', false, 'message', 'This is not an online refund.'); end if;
  if not (r.status = 'Received' or (r.status = 'Done' and r.refund_status = 'failed')) then return jsonb_build_object('ok', false, 'message', 'Not possible now.'); end if;
  if r.inspected_at is null then return jsonb_build_object('ok', false, 'message', 'Check the item first.'); end if;
  -- Two quick taps must never send the money twice.
  if r.refund_try_at > now() - interval '60 seconds' then return jsonb_build_object('ok', false, 'message', 'The refund is being sent. Please wait one minute.'); end if;
  select * into o from public.sg_orders where id = r.order_id for update;
  if not coalesce(o.payment_verified, false) or coalesce(o.rzp_payment_id, '') = '' or o.refund_id is not null then return jsonb_build_object('ok', false, 'message', 'No online payment to refund.'); end if;
  select coalesce(sum(refund_amount), 0) into others from public.sg_returns where order_id = r.order_id and id <> r.id and kind = 'return' and refund_status is not null;
  if r.refund_amount <= 0 or r.refund_amount + others > o.total_amount then return jsonb_build_object('ok', false, 'message', 'Refund is more than the customer paid.'); end if;
  -- "failed" until Razorpay answers, so a broken connection can always be tried again (the payment server looks for an existing refund first).
  update public.sg_returns set status = 'Done', refund_status = 'failed', refund_note = 'Refund not confirmed yet', refund_try_at = now(), refund_method = 'Razorpay', closed_at = now() where id = r.id;
  return jsonb_build_object('ok', true, 'payment_id', o.rzp_payment_id, 'amount', r.refund_amount, 'order_id', o.id);
end $fn$;

create or replace function public.sg_return_refund_set_svc(p_id text, p_status text, p_refund_id text, p_note text)
returns void language sql security definer set search_path = '' as $fn$
  update public.sg_returns set refund_status = p_status, refund_id = coalesce(nullif(p_refund_id, ''), refund_id), refund_note = nullif(p_note, ''), refund_try_at = null where id = p_id;
$fn$;

revoke all on function private.sg_return_new(boolean, text, integer, integer, text, text, text, text, text, jsonb), private.sg_stock_move(text, text, text, integer), private.sg_return_photo_ok(text), private.sg_return_unhold(text) from public, anon, authenticated;
revoke all on function public.sg_return_create_owner(text, integer, integer, text, text, text, text, text, jsonb), public.sg_return_create(text, integer, integer, text, text, text, text, text, jsonb), public.sg_return_posted(text, text, numeric, text, text),
  public.sg_return_cancel(text), public.sg_return_admin(text, text, text, boolean) from public, anon;
grant execute on function public.sg_return_create_owner(text, integer, integer, text, text, text, text, text, jsonb), public.sg_return_create(text, integer, integer, text, text, text, text, text, jsonb), public.sg_return_posted(text, text, numeric, text, text),
  public.sg_return_cancel(text), public.sg_return_admin(text, text, text, boolean) to authenticated;
revoke all on function public.sg_return_refund_svc(text, boolean), public.sg_return_refund_set_svc(text, text, text, text) from public, anon, authenticated;
grant execute on function public.sg_return_refund_svc(text, boolean), public.sg_return_refund_set_svc(text, text, text, text) to service_role;
grant select, update on public.sg_returns to service_role;

select 'returns ready' as result;
