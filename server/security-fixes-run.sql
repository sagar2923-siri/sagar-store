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

-- ---------- self-test (changes nothing: the test part is undone automatically) ----------
create temp table if not exists sg_fix_check(line text);
truncate sg_fix_check;
do $t$
declare a record; s record; pid text; out text := ''; r text;
begin
  begin
    select u.id, u.email into a from private.sg_admins ad join auth.users u on lower(u.email)=lower(ad.email) limit 1;
    select u.id, u.email into s from private.sg_staff st join auth.users u on lower(u.email)=lower(st.email) limit 1;
    select id into pid from public.sg_products limit 1;
    perform set_config('request.jwt.claims', json_build_object('sub',a.id,'role','authenticated','email',lower(a.email),'aal','aal1')::text, true);
    out := out || '1 owner, 2-step off: ' || private.is_sg_admin()::text || ' (want true)|';
    insert into auth.mfa_factors(id,user_id,friendly_name,factor_type,status,created_at,updated_at) values (gen_random_uuid(),a.id,'self-test','totp','verified',now(),now());
    out := out || '2 owner, 2-step on, password only: ' || private.is_sg_admin()::text || ' (want false)|';
    perform set_config('request.jwt.claims', json_build_object('sub',a.id,'role','authenticated','email',lower(a.email),'aal','aal2')::text, true);
    out := out || '3 owner, 2-step on, code typed: ' || private.is_sg_admin()::text || ' (want true)|';
    set local role authenticated;
    begin update public.sg_products set price = price + 1 where id = pid; get diagnostics r = row_count; out := out || '4 owner price change rows: ' || r || ' (want 1)|';
    exception when others then out := out || '4 owner price change: ERROR ' || sqlerrm || '|'; end;
    reset role;
    if s.id is not null then
      perform set_config('request.jwt.claims', json_build_object('sub',s.id,'role','authenticated','email',lower(s.email),'aal','aal1')::text, true);
      set local role authenticated;
      begin update public.sg_products set price = price + 5 where id = pid; out := out || '5 staff price: ALLOWED (bad)|';
      exception when others then out := out || '5 staff price: blocked (good)|'; end;
      begin update public.sg_products set variants_json = (select jsonb_agg(jsonb_set(e,'{price}', to_jsonb(1)))::text from jsonb_array_elements(variants_json::jsonb) e) where id = pid; out := out || '6 staff size price: ALLOWED (bad)|';
      exception when others then out := out || '6 staff size price: blocked (good)|'; end;
      begin update public.sg_products set variants_json = (select jsonb_agg(jsonb_set(e,'{stock}', to_jsonb(coalesce((e->>'stock')::int,0)+1)))::text from jsonb_array_elements(variants_json::jsonb) e), stock = stock + 1 where id = pid; get diagnostics r = row_count; out := out || '7 staff stock change rows: ' || r || ' (want 1)|';
      exception when others then out := out || '7 staff stock change: ERROR ' || sqlerrm || '|'; end;
      reset role;
    end if;
    perform set_config('request.jwt.claims', '', true);
    begin update public.sg_products set stock = stock where id = pid; get diagnostics r = row_count; out := out || '8 server update rows: ' || r || ' (want 1)|';
    exception when others then out := out || '8 server update: ERROR ' || sqlerrm || '|'; end;
    perform set_config('request.jwt.claims', '{"sub":"00000000-0000-4000-8000-0000000000aa","role":"authenticated","phone":"919999999999"}', true);
    out := out || '9 customer is admin: ' || private.is_sg_admin()::text || ' (want false)|';
    raise exception 'SELFTEST:%', out;
  exception when others then
    reset role;
    out := sqlerrm;
  end;
  insert into sg_fix_check select unnest(string_to_array(replace(out, 'SELFTEST:', ''), '|'));
end $t$;
select line as "Result" from sg_fix_check where line <> '';
