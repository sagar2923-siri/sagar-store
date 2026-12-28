-- Sagar Garments: "Undelivered parcels" page.
-- Safe to run more than once. No order data is changed by running it.
-- Run this BEFORE publishing the matching admin.html.
-- ndr = { reason, at, contacted_at, fails }: what the owner typed for a parcel that did not reach the customer.
-- News from India Post stays in ip_events; the page reads both. Staff cannot change it (sg_orders_staff_guard).

alter table public.sg_orders add column if not exists ndr jsonb;

select 'undelivered ready' as result;
