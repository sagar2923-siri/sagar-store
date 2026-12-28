-- Sagar Garments: tracking link for "Other courier" parcels.
-- Safe to run more than once. Adds one empty column; no order is changed.
-- Run this BEFORE publishing the matching index.html and admin.html.
alter table public.sg_orders add column if not exists tracking_link text;

-- Same as before, plus: packing staff may also save the tracking link.
create or replace function private.sg_orders_staff_guard()
returns trigger language plpgsql security definer set search_path = '' as $fn$
declare skip text[] := array['status','tracking_id','tracking_link','reservation_expires_at','delivery_mode','delivery_name','delivery_phone','shipped_at','delivered_at','accepted_at'];
begin
  if auth.uid() is null or private.is_sg_admin() then return new; end if;
  if private.sg_staff_perm('orders') <> 'ship' then return new; end if;
  if (to_jsonb(new) - skip) is distinct from (to_jsonb(old) - skip) then
    raise exception 'Staff can only update shipping status and tracking ID';
  end if;
  if new.status is distinct from old.status then
    if old.status in ('Cancelled','Expired','Pending Payment','Awaiting Payment')
       or new.status not in ('Shipped','Delivered') then
      raise exception 'Staff can only mark orders Shipped or Delivered';
    end if;
  end if;
  return new;
end $fn$;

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
    update public.sg_orders set status = 'Confirmed', shipped_at = null, tracking_id = null, tracking_link = null,
      delivery_mode = null, delivery_name = null, delivery_phone = null where id = o.id;
    return jsonb_build_object('ok', true, 'status', 'Confirmed');
  end if;
  return jsonb_build_object('ok', false, 'message', 'This order cannot go back.');
end $fn$;


select 'courier-link ready' as result;
