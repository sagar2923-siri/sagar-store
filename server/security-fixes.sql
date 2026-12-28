-- Sagar Garments – security fixes from the 21-12-2026 audit.
-- Safe to run more than once.
--
-- 1) 2-step login: once an admin or staff login has turned on 2-step login
--    (authenticator app code), the database treats that login as admin/staff
--    ONLY after the code was entered (session level aal2). A stolen password
--    alone then opens nothing. Logins without 2-step keep working as before.
-- 2) Staff with "Products: Edit" can no longer change selling price or MRP
--    (product or size/colour rows). Stock, photos, names etc. stay editable.
--    Only the owner changes prices.
-- 3) Remove old backup tables from 08-12-2026 (old test orders, not used).

-- ---------- 1) 2-step login ----------
create or replace function private.sg_mfa_ok()
returns boolean
language sql
stable
security definer
set search_path to ''
as $$
  select coalesce(auth.jwt() ->> 'aal', '') = 'aal2'
      or not exists (
        select 1 from auth.mfa_factors f
         where f.user_id = auth.uid() and f.status = 'verified')
$$;
revoke all on function private.sg_mfa_ok() from public, anon;
grant execute on function private.sg_mfa_ok() to authenticated;

create or replace function private.is_sg_admin()
returns boolean
language sql
stable
security definer
set search_path to ''
as $$
  select exists (
    select 1 from private.sg_admins a
    join auth.users u on u.id = auth.uid()
    where lower(a.email) = lower(coalesce(auth.jwt() ->> 'email', ''))
      and lower(u.email) = lower(a.email)
      and u.email_confirmed_at is not null
      and coalesce(u.is_anonymous, false) = false
  ) and private.sg_mfa_ok()
$$;

create or replace function private.sg_staff_perm(p_kind text)
returns text
language sql
stable
security definer
set search_path to ''
as $$
  select case when not private.sg_mfa_ok() then 'off' else coalesce((
    select case when p_kind = 'products' then s.products when p_kind = 'orders' then s.orders else 'off' end
      from private.sg_staff s
      join auth.users u on u.id = auth.uid()
     where lower(s.email) = lower(u.email)
       and lower(s.email) = lower(coalesce(auth.jwt() ->> 'email', ''))
       and u.email_confirmed_at is not null
       and coalesce(u.is_anonymous, false) = false
     limit 1), 'off') end
$$;

-- ---------- 2) staff cannot change prices ----------
create or replace function private.sg_products_price_guard()
returns trigger
language plpgsql
security definer
set search_path to ''
as $$
declare
  v_old_prices numeric[]; v_old_mrps numeric[]; v_bad boolean := false;
  v_new jsonb; v_old jsonb;
begin
  -- Only staff logins are checked. Owner, checkout and server jobs are not affected.
  if private.is_sg_admin() or private.sg_staff_perm('products') <> 'edit' then
    return new;
  end if;
  if new.price is distinct from old.price or new.mrp is distinct from old.mrp then
    raise exception 'Only the owner can change prices.' using errcode = '42501';
  end if;
  begin v_old := coalesce(nullif(old.variants_json, ''), '[]')::jsonb; exception when others then v_old := '[]'; end;
  begin v_new := coalesce(nullif(new.variants_json, ''), '[]')::jsonb; exception when others then v_new := '[]'; end;
  if jsonb_typeof(v_old) <> 'array' then v_old := '[]'; end if;
  if jsonb_typeof(v_new) <> 'array' then v_new := '[]'; end if;
  select array_agg(distinct p) into v_old_prices from (
    select old.price as p
    union all
    select nullif(e->>'price', '')::numeric from jsonb_array_elements(v_old) e where (e->>'price') ~ '^[0-9]+(\.[0-9]+)?$'
  ) x where p is not null;
  select array_agg(distinct m) into v_old_mrps from (
    select old.mrp as m
    union all
    select nullif(e->>'mrp', '')::numeric from jsonb_array_elements(v_old) e where (e->>'mrp') ~ '^[0-9]+(\.[0-9]+)?$'
  ) x where m is not null;
  select exists (
    select 1 from jsonb_array_elements(v_new) e
     where (coalesce(e->>'price', '') <> '' and (
              (e->>'price') !~ '^[0-9]+(\.[0-9]+)?$'
              or not ((e->>'price')::numeric = any (coalesce(v_old_prices, '{}')))))
        or (coalesce(e->>'mrp', '') <> '' and (
              (e->>'mrp') !~ '^[0-9]+(\.[0-9]+)?$'
              or not ((e->>'mrp')::numeric = any (coalesce(v_old_mrps, '{}')))))
  ) into v_bad;
  if v_bad then
    raise exception 'Only the owner can change prices.' using errcode = '42501';
  end if;
  return new;
end $$;
revoke all on function private.sg_products_price_guard() from public, anon, authenticated;

drop trigger if exists sg_products_price_guard on public.sg_products;
create trigger sg_products_price_guard
  before update on public.sg_products
  for each row execute function private.sg_products_price_guard();

-- ---------- 3) old backup tables ----------
drop table if exists private.bk_20261208_functions;
drop table if exists private.bk_20261208_orders;
drop table if exists private.bk_20261208_products;
drop table if exists private.bk_20261208_settings;
