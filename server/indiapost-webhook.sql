-- Sagar Garments: India Post COD barcode series + tracking webhook. Safe to run more than once.

-- 1) Barcode serial from a chosen series: p_kind = 'cod' uses cod_series_*, anything else the main series.
create or replace function public.sg_ip_take_serial_kind(p_kind text)
returns bigint language plpgsql security definer set search_path to '' as $$
declare v_next bigint; v_to bigint; k text := case when p_kind = 'cod' then 'cod_series_' else 'series_' end;
begin
  select coalesce((ip_cfg->>(k||'next'))::bigint, (ip_cfg->>(k||'from'))::bigint), (ip_cfg->>(k||'to'))::bigint
    into v_next, v_to from public.sg_admin_settings where id = 1 for update;
  if v_next is null then return null; end if;
  if v_to is not null and v_next > v_to then return -1; end if;
  update public.sg_admin_settings set ip_cfg = jsonb_set(ip_cfg, array[k||'next'], to_jsonb(v_next + 1)) where id = 1;
  return v_next;
end $$;
revoke all on function public.sg_ip_take_serial_kind(text) from public, anon, authenticated;
grant execute on function public.sg_ip_take_serial_kind(text) to service_role;

-- 2) Secret key in the webhook links (admin reads it to copy the links; created on first use).
create or replace function public.sg_ip_webhook_key()
returns text language plpgsql security definer set search_path to '' as $$
declare v text;
begin
  if not private.is_sg_admin() then return null; end if;
  select value into v from private.sg_secrets where name = 'ip_webhook_key';
  if v is null then
    v := encode(extensions.gen_random_bytes(18), 'hex');
    insert into private.sg_secrets(name, value, updated_at) values ('ip_webhook_key', v, now());
  end if;
  return v;
end $$;
revoke all on function public.sg_ip_webhook_key() from public, anon;
grant execute on function public.sg_ip_webhook_key() to authenticated;

-- 3) Last webhook calls from India Post (for checking the format). Only the server reads/writes it.
create table if not exists private.sg_ip_webhook_log (
  id bigserial primary key, at timestamptz not null default now(), kind text, body jsonb
);
create or replace function public.sg_ip_webhook_save(p_kind text, p_body jsonb)
returns void language sql security definer set search_path to '' as $$
  insert into private.sg_ip_webhook_log(kind, body) values (left(p_kind, 20), p_body);
  delete from private.sg_ip_webhook_log where id < (select max(id) - 500 from private.sg_ip_webhook_log);
$$;
revoke all on function public.sg_ip_webhook_save(text, jsonb) from public, anon, authenticated;
grant execute on function public.sg_ip_webhook_save(text, jsonb) to service_role;
create or replace function public.sg_ip_webhook_secret()
returns text language sql security definer set search_path to '' as $$
  select value from private.sg_secrets where name = 'ip_webhook_key'
$$;
revoke all on function public.sg_ip_webhook_secret() from public, anon, authenticated;
grant execute on function public.sg_ip_webhook_secret() to service_role;
