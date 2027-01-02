-- Sagar Garments: storage for the staff attendance and salary app (admin-staff.html).
-- Safe to run more than once. It only adds new things: orders, products and customers are not touched.
-- Run this BEFORE publishing admin-staff.html.
--
-- Who can use it: the owner login only, with its 2-step code (private.is_sg_admin).
-- Staff logins, customers and visitors get "Only the owner can open this page."
-- The tables are in the private schema, so nothing can read them except the four functions below.
--
-- sg_payroll       one row: the current staff book (employees, attendance, leave, money, approved salaries)
-- sg_payroll_copy  a copy after every save: the newest 40, and the last one of each day for 400 days
-- sg_payroll_log   what was changed and when. Rows are only added, never changed.

create table if not exists private.sg_payroll (
  id smallint primary key default 1 check (id = 1),
  rev integer not null,
  save_id uuid not null,
  doc jsonb not null,
  updated_at timestamptz not null default now()
);
create table if not exists private.sg_payroll_copy (
  rev integer primary key,
  at timestamptz not null default now(),
  doc jsonb not null
);
create table if not exists private.sg_payroll_log (
  id bigint generated always as identity primary key,
  at timestamptz not null default now(),
  who text not null,
  what text not null
);
alter table private.sg_payroll enable row level security;
alter table private.sg_payroll_copy enable row level security;
alter table private.sg_payroll_log enable row level security;
revoke all on private.sg_payroll, private.sg_payroll_copy, private.sg_payroll_log from public, anon, authenticated;

create or replace function private.sg_payroll_owner() returns void
language plpgsql stable security definer set search_path to '' as $$
begin
  if not coalesce(private.is_sg_admin(), false) then
    raise exception 'Only the owner can open this page.' using errcode = '42501';
  end if;
end $$;
revoke all on function private.sg_payroll_owner() from public, anon, authenticated;

create or replace function public.sg_payroll_load() returns jsonb
language plpgsql stable security definer set search_path to '' as $$
begin
  perform private.sg_payroll_owner();
  return jsonb_build_object(
    'rev', coalesce((select rev from private.sg_payroll), 0),
    'doc', (select doc from private.sg_payroll),
    'log', coalesce((select jsonb_agg(jsonb_build_object('t', l.at, 'x', l.what) order by l.id desc)
                       from (select * from private.sg_payroll_log order by id desc limit 60) l), '[]'::jsonb));
end $$;

-- p_rev is the version the phone started from. If another phone saved in between, nothing is written.
-- p_save_id makes a repeated send of the same save harmless.
create or replace function public.sg_payroll_save(p_doc jsonb, p_rev integer, p_save_id uuid, p_log text[] default '{}', p_restore boolean default false)
returns jsonb
language plpgsql security definer set search_path to '' as $$
declare v private.sg_payroll%rowtype; v_rev integer; v_who text := lower(coalesce(auth.jwt() ->> 'email', ''));
begin
  perform private.sg_payroll_owner();
  if p_save_id is null or p_rev is null or jsonb_typeof(p_doc) is distinct from 'object'
     or jsonb_typeof(p_doc -> 'emp') is distinct from 'array' or jsonb_typeof(p_doc -> 'tx') is distinct from 'array'
     or jsonb_typeof(p_doc -> 'att') is distinct from 'object' or jsonb_typeof(p_doc -> 'appr') is distinct from 'object'
     or jsonb_typeof(p_doc -> 'rules') is distinct from 'object' then
    raise exception 'The staff records are not complete.' using errcode = '22023';
  end if;
  if pg_column_size(p_doc) > 4000000 or coalesce(array_length(p_log, 1), 0) > 2000 then
    raise exception 'The staff records are too large.' using errcode = '22023';
  end if;
  perform pg_advisory_xact_lock(7203391);
  select * into v from private.sg_payroll;
  if found and v.save_id = p_save_id then return jsonb_build_object('ok', true, 'rev', v.rev); end if;
  if coalesce(v.rev, 0) <> p_rev then return jsonb_build_object('ok', false, 'rev', v.rev); end if;
  -- Employees and money entries are never lost by a save. A cancelled entry stays, marked as cancelled.
  if v.rev is not null and not p_restore and exists (
       select 1 from jsonb_array_elements((v.doc -> 'emp') || (v.doc -> 'tx')) o
        where not exists (select 1 from jsonb_array_elements((p_doc -> 'emp') || (p_doc -> 'tx')) n where n ->> 'id' = o ->> 'id')) then
    raise exception 'This save would remove an employee or a money entry, so it was stopped.' using errcode = '22023';
  end if;
  v_rev := p_rev + 1;
  insert into private.sg_payroll (id, rev, save_id, doc) values (1, v_rev, p_save_id, p_doc)
    on conflict (id) do update set rev = excluded.rev, save_id = excluded.save_id, doc = excluded.doc, updated_at = now();
  insert into private.sg_payroll_copy (rev, doc) values (v_rev, p_doc);
  insert into private.sg_payroll_log (who, what) select v_who, left(x, 300) from unnest(p_log) with ordinality u(x, n) where x <> '' order by n;
  delete from private.sg_payroll_copy c
   where c.rev <= v_rev - 40
     and (c.at < now() - interval '400 days'
       or exists (select 1 from private.sg_payroll_copy d where d.rev > c.rev
                   and (d.at at time zone 'Asia/Kolkata')::date = (c.at at time zone 'Asia/Kolkata')::date));
  return jsonb_build_object('ok', true, 'rev', v_rev);
end $$;

-- The list of saved copies (last one of each day), and one copy to look at or restore.
create or replace function public.sg_payroll_copies() returns jsonb
language plpgsql stable security definer set search_path to '' as $$
begin
  perform private.sg_payroll_owner();
  return coalesce((select jsonb_agg(jsonb_build_object('rev', d.rev, 't', d.at) order by d.rev desc) from (
    select distinct on ((at at time zone 'Asia/Kolkata')::date) rev, at from private.sg_payroll_copy
     order by (at at time zone 'Asia/Kolkata')::date desc, rev desc limit 30) d), '[]'::jsonb);
end $$;
create or replace function public.sg_payroll_copy(p_rev integer) returns jsonb
language plpgsql stable security definer set search_path to '' as $$
begin
  perform private.sg_payroll_owner();
  return (select doc from private.sg_payroll_copy where rev = p_rev);
end $$;

revoke all on function public.sg_payroll_load(), public.sg_payroll_save(jsonb, integer, uuid, text[], boolean),
  public.sg_payroll_copies(), public.sg_payroll_copy(integer) from public, anon;
grant execute on function public.sg_payroll_load(), public.sg_payroll_save(jsonb, integer, uuid, text[], boolean),
  public.sg_payroll_copies(), public.sg_payroll_copy(integer) to authenticated;

select 'staff app storage ready' as result;
