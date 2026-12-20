-- Sagar Garments: remember when India Post paid the COD money for an order.
-- Safe to run more than once. Adds one empty column; nothing else changes.
alter table public.sg_orders add column if not exists cod_received_at timestamptz;
