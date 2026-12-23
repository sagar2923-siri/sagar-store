-- Sagar Garments: orders move forward only. One-step undo, "parcel came back", and safe cancel.
-- Safe to run more than once. No order data is changed by running it.
-- Run this BEFORE publishing the matching admin.html.

alter table public.sg_orders add column if not exists cod_received_at timestamptz;

-- Pressed by mistake: Delivered -> Shipped, or Shipped -> Confirmed (accepted stays).
create or replace function public.sg_order_undo(p_order_id text, p_from text)
returns jsonb language plpgsql security definer set search_path = '' as $fn$
declare o record;
begin
  if private.is_sg_admin() is not true then return jsonb_build_object('ok', false, 'message', 'Only the owner can do this.'); end if;
  select * into o from public.sg_orders where id = p_order_id for update;
  if not found then return jsonb_build_object('ok', false, 'message', 'Order not found.'); end if;
  if o.status is distinct from p_from then return jsonb_build_object('ok', false, 'message', 'This order has already changed. Please check it again.'); end if;
  if o.status = 'Delivered' then
    if exists (select 1 from public.sg_returns where order_id = o.id) then
      return jsonb_build_object('ok', false, 'message', 'The customer already asked for a return or exchange, so this cannot go back.'); end if;
    if o.cod_received_at is not null then
      return jsonb_build_object('ok', false, 'message', 'The COD money is already marked received, so this cannot go back.'); end if;
    update public.sg_orders set status = 'Shipped', delivered_at = null where id = o.id;
    return jsonb_build_object('ok', true, 'status', 'Shipped');
  elsif o.status = 'Shipped' then
    if o.ip_booked_at is not null then
      return jsonb_build_object('ok', false, 'message', 'This parcel is booked with India Post, so it cannot go back.'); end if;
    update public.sg_orders set status = 'Confirmed', shipped_at = null, tracking_id = null,
      delivery_mode = null, delivery_name = null, delivery_phone = null where id = o.id;
    return jsonb_build_object('ok', true, 'status', 'Confirmed');
  end if;
  return jsonb_build_object('ok', false, 'message', 'This order cannot go back.');
end $fn$;

-- The parcel is back in the shop. Stock is added only here, and only when the item is good.
-- Money paid online is NOT sent automatically: refund_status 'failed' shows the owner a "Send refund" button.
create or replace function public.sg_order_came_back(p_order_id text, p_good boolean)
returns jsonb language plpgsql security definer set search_path = '' as $fn$
declare o record; st text;
begin
  if private.is_sg_admin() is not true then return jsonb_build_object('ok', false, 'message', 'Only the owner can do this.'); end if;
  if p_good is null then return jsonb_build_object('ok', false, 'message', 'Choose good or damaged.'); end if;
  select * into o from public.sg_orders where id = p_order_id for update;
  if not found then return jsonb_build_object('ok', false, 'message', 'Order not found.'); end if;
  if o.status <> 'Shipped' then return jsonb_build_object('ok', false, 'message', 'This order is not in Shipped now. Please check it again.'); end if;
  if p_good then perform private.sg_restore_stock_core(o.id); end if;
  if coalesce(o.payment_verified, false) and o.payment_method <> 'COD' and o.refund_id is null then
    st := case when o.payment_method = 'ONLINE' and coalesce(o.rzp_payment_id, '') <> '' then 'failed' else 'manual' end;
  end if;
  update public.sg_orders set status = 'Cancelled', cancelled_by = 'came_back', cancelled_at = now(),
    cancel_reason = 'Parcel came back', reservation_expires_at = null,
    refund_status = coalesce(st, refund_status),
    refund_amount = case when st is null then refund_amount else total_amount end,
    refund_note = case when st is null then refund_note else 'Parcel came back' end
  where id = o.id;
  return jsonb_build_object('ok', true, 'refund', st);
end $fn$;

-- Same as before, except: a shipped order can no longer be cancelled by anyone (use "Parcel came back"),
-- and a paid order cancelled before shipping is always refunded.
create or replace function public.sg_cancel_order_svc(p_order_id text, p_by text)
returns jsonb language plpgsql security definer set search_path = '' as $fn$
declare o record; shipped boolean; need_refund boolean; manual boolean;
begin
  select * into o from public.sg_orders where id = p_order_id for update;
  if not found then return jsonb_build_object('ok', false, 'message', 'Order not found.'); end if;
  if o.status in ('Cancelled', 'Expired') then return jsonb_build_object('ok', false, 'message', 'This order is already cancelled.'); end if;
  shipped := o.status in ('Shipped', 'Delivered') or coalesce(o.tracking_id, '') <> '' or o.ip_booked_at is not null;
  if p_by = 'customer' then
    if shipped then return jsonb_build_object('ok', false, 'message', 'This order is already shipped, so it cannot be cancelled. Please call the shop.'); end if;
    if o.accepted_at is not null then return jsonb_build_object('ok', false, 'accepted', true, 'message', 'The shop has already confirmed this order. To cancel, please contact the seller.'); end if;
  elsif o.status in ('Shipped', 'Delivered') then
    return jsonb_build_object('ok', false, 'message', 'This order is already shipped. When the parcel comes back, use "Parcel came back".');
  end if;
  need_refund := o.payment_method = 'ONLINE' and coalesce(o.payment_verified, false) and coalesce(o.rzp_payment_id, '') <> '' and o.refund_id is null;
  manual := not need_refund and o.payment_method not in ('COD', 'ONLINE') and coalesce(o.payment_verified, false);
  perform private.sg_restore_stock_core(p_order_id);
  update public.sg_orders set status = 'Cancelled', reservation_expires_at = null, cancelled_by = p_by, cancelled_at = now(),
    refund_status = case when need_refund then 'pending' when manual then 'manual' else refund_status end,
    refund_amount = case when need_refund or manual then total_amount else refund_amount end
  where id = p_order_id;
  return jsonb_build_object('ok', true, 'refund_needed', need_refund, 'manual_refund', manual, 'shipped', shipped,
    'payment_id', o.rzp_payment_id, 'amount', o.total_amount);
end $fn$;

revoke all on function public.sg_order_undo(text, text), public.sg_order_came_back(text, boolean) from public, anon;
grant execute on function public.sg_order_undo(text, text), public.sg_order_came_back(text, boolean) to authenticated;
revoke all on function public.sg_cancel_order_svc(text, text) from public, anon, authenticated;
grant execute on function public.sg_cancel_order_svc(text, text) to service_role;

select 'order-steps ready' as result;
