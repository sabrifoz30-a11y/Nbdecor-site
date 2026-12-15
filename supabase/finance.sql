-- Finance (المالية): wallets, money moves, expenses, config. Owner-only.
create table if not exists public.fin_wallets (
  id bigserial primary key, store_id text not null, name text not null, is_default boolean not null default false,
  created_at timestamptz not null default now());
create table if not exists public.fin_moves (
  id bigserial primary key, store_id text not null, wallet_id bigint references public.fin_wallets(id) on delete set null,
  kind text not null, dir text not null check (dir in ('in','out')), amount numeric not null check (amount >= 0),
  note text, at timestamptz not null default now(), ref jsonb, created_at timestamptz not null default now(), by uuid);
create index if not exists fin_moves_store_at on public.fin_moves(store_id, at);
create table if not exists public.fin_costs (
  id bigserial primary key, store_id text not null, name text not null, amount numeric not null check (amount >= 0),
  cur text not null default 'DZD', cat text not null default 'other', mode text not null default 'once',
  at date not null default current_date, scope text not null default 'all', pid text, wallet_id bigint,
  plat text, active boolean not null default true, created_at timestamptz not null default now());
create index if not exists fin_costs_store on public.fin_costs(store_id);
create table if not exists public.fin_cfg (store_id text primary key, data jsonb not null default '{}'::jsonb, updated_at timestamptz default now());
alter table public.fin_wallets enable row level security;
alter table public.fin_moves enable row level security;
alter table public.fin_costs enable row level security;
alter table public.fin_cfg enable row level security;
do $$ declare t text; begin
  foreach t in array array['fin_wallets','fin_moves','fin_costs','fin_cfg'] loop
    execute format('drop policy if exists "owner %1$s" on public.%1$s', t);
    execute format('create policy "owner %1$s" on public.%1$s for all using (store_id = public.my_store() and public.my_role() = ''owner'') with check (store_id = public.my_store() and public.my_role() = ''owner'')', t);
    execute format('revoke all on public.%1$s from anon', t);
  end loop; end $$;
