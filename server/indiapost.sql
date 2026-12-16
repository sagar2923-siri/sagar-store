-- Sagar Garments: India Post page (copy ALL of this into Supabase > SQL Editor > Run)
-- Safe to run more than once.

-- 1) India Post setup (customer id, contract ids, barcode series, office) in the admin-only table
alter table public.sg_admin_settings add column if not exists ip_cfg jsonb not null default '{}'::jsonb;

-- 2) India Post details on each order
alter table public.sg_orders add column if not exists ip_service text;
alter table public.sg_orders add column if not exists ip_weight_g integer;
alter table public.sg_orders add column if not exists ip_tariff numeric;
alter table public.sg_orders add column if not exists ip_booked_at timestamptz;
alter table public.sg_orders add column if not exists ip_last_event text;
alter table public.sg_orders add column if not exists ip_last_event_at timestamptz;
alter table public.sg_orders add column if not exists ip_events jsonb;
alter table public.sg_orders add column if not exists ip_try_barcode text;
alter table public.sg_orders add column if not exists ip_mode text;          -- DROPOFF or PICKUP
alter table public.sg_orders add column if not exists ip_pickup text;        -- pickup date + slot

-- 3) India Post login + proxy line are secret: saved only in private.sg_secrets
create or replace function public.set_sg_ip_secrets(p_user text, p_pass text, p_proxy text)
returns boolean language plpgsql security definer set search_path to '' as $$
begin
  if not private.is_sg_admin() then raise exception 'not allowed'; end if;
  if nullif(trim(coalesce(p_user,'')),'') is not null then
    insert into private.sg_secrets(name, value, updated_at) values ('ip_user', trim(p_user), now())
    on conflict (name) do update set value = excluded.value, updated_at = now();
  end if;
  if nullif(trim(coalesce(p_pass,'')),'') is not null then
    insert into private.sg_secrets(name, value, updated_at) values ('ip_pass', p_pass, now())
    on conflict (name) do update set value = excluded.value, updated_at = now();
  end if;
  if nullif(trim(coalesce(p_proxy,'')),'') is not null then
    insert into private.sg_secrets(name, value, updated_at)
    values ('ip_proxy', regexp_replace(trim(p_proxy), '^PROXY=', ''), now())
    on conflict (name) do update set value = excluded.value, updated_at = now();
  end if;
  return true;
end $$;

create or replace function public.sg_ip_status()
returns jsonb language plpgsql security definer set search_path to '' as $$
begin
  if not private.is_sg_admin() then return null; end if;
  return jsonb_build_object(
    'has_user',  exists(select 1 from private.sg_secrets where name = 'ip_user'),
    'has_pass',  exists(select 1 from private.sg_secrets where name = 'ip_pass'),
    'has_proxy', exists(select 1 from private.sg_secrets where name = 'ip_proxy'),
    'user', (select left(value, 3) || '…' from private.sg_secrets where name = 'ip_user'));
end $$;

-- read by the server function only (service_role)
create or replace function public.sg_ip_secret(p_name text)
returns text language sql security definer set search_path to '' as $$
  select value from private.sg_secrets where name = p_name and p_name in ('ip_user','ip_pass','ip_proxy')
$$;

-- take the next barcode number from the series (server function only)
create or replace function public.sg_ip_take_serial()
returns bigint language plpgsql security definer set search_path to '' as $$
declare v_next bigint; v_to bigint;
begin
  select coalesce((ip_cfg->>'series_next')::bigint, (ip_cfg->>'series_from')::bigint), (ip_cfg->>'series_to')::bigint
    into v_next, v_to from public.sg_admin_settings where id = 1 for update;
  if v_next is null then return null; end if;
  if v_to is not null and v_next > v_to then return -1; end if;
  update public.sg_admin_settings set ip_cfg = jsonb_set(ip_cfg, '{series_next}', to_jsonb(v_next + 1)) where id = 1;
  return v_next;
end $$;

revoke all on function public.set_sg_ip_secrets(text,text,text) from public, anon;
grant execute on function public.set_sg_ip_secrets(text,text,text) to authenticated;
revoke all on function public.sg_ip_status() from public, anon;
grant execute on function public.sg_ip_status() to authenticated;
revoke all on function public.sg_ip_secret(text) from public, anon, authenticated;
grant execute on function public.sg_ip_secret(text) to service_role;
revoke all on function public.sg_ip_take_serial() from public, anon, authenticated;
grant execute on function public.sg_ip_take_serial() to service_role;

select 'India Post setup OK' as result;
