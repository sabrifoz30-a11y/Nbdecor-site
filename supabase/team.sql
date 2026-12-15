-- Team management: salaries, payments, order distribution (assign new orders to confirmers)
alter table public.orders add column if not exists assigned_to uuid;
alter table public.orders add column if not exists assigned_at timestamptz;
create index if not exists orders_assigned_idx on public.orders(store_id, assigned_to);

create table if not exists public.team_members (
  store_id text not null, uid uuid not null, salary integer not null default 0, recv boolean not null default false,
  updated_at timestamptz default now(), primary key (store_id, uid));
create table if not exists public.team_pay (
  id bigserial primary key, store_id text not null, uid uuid not null, amount integer not null, note text,
  at timestamptz not null default now(), by uuid);
create table if not exists public.team_cfg (store_id text primary key, data jsonb not null default '{}'::jsonb, updated_at timestamptz default now());
alter table public.team_members enable row level security;
alter table public.team_pay enable row level security;
alter table public.team_cfg enable row level security;
drop policy if exists "owner team members" on public.team_members;
create policy "owner team members" on public.team_members for all
  using (store_id = public.my_store() and public.my_role() = 'owner') with check (store_id = public.my_store() and public.my_role() = 'owner');
drop policy if exists "member reads own" on public.team_members;
create policy "member reads own" on public.team_members for select using (uid = auth.uid());
drop policy if exists "owner team pay" on public.team_pay;
create policy "owner team pay" on public.team_pay for all
  using (store_id = public.my_store() and public.my_role() = 'owner') with check (store_id = public.my_store() and public.my_role() = 'owner');
drop policy if exists "owner team cfg" on public.team_cfg;
create policy "owner team cfg" on public.team_cfg for all
  using (store_id = public.my_store() and public.my_role() = 'owner') with check (store_id = public.my_store() and public.my_role() = 'owner');

-- members who can receive orders now
create or replace function public.team_eligible(st text) returns setof uuid language sql stable security definer set search_path = public as $$
  select m.uid from public.team_members m
    join public.profiles p on p.id = m.uid
    join auth.users u on u.id = m.uid
  where m.store_id = st and m.recv and (p.role in ('confirmer') and p.store_id = st or p.role = 'owner' and exists (select 1 from public.stores s where s.id = st and s.owner_id = p.id))
    and coalesce(u.banned_until <= now(), true)
$$;

-- choose a member for an order (null = none). skip: member to avoid (when pulling back)
create or replace function public.team_pick(st text, o public.orders, skip uuid default null) returns uuid language plpgsql stable security definer set search_path = public as $$
declare cfg jsonb; mode text; r jsonb; pick uuid;
begin
  select data into cfg from public.team_cfg where store_id = st;
  cfg := coalesce(cfg, '{}'::jsonb);
  -- exceptions, first match wins. rule: {t: wil|src|tot|pid, vs: [values] (or legacy v), uids: [members] (or legacy uid)}
  for r in select * from jsonb_array_elements(case when jsonb_typeof(cfg->'rules') = 'array' then cfg->'rules' else '[]'::jsonb end) loop
    if (r->>'t' in ('wil','src','pid') and exists (select 1 from jsonb_array_elements_text(case when jsonb_typeof(r->'vs') = 'array' then r->'vs' else jsonb_build_array(r->>'v') end) val where
           (r->>'t' = 'wil' and coalesce(o.customer->>'wilaya_no','') = val)
        or (r->>'t' = 'src' and (case when val = 'lp' then exists (select 1 from jsonb_array_elements(case when jsonb_typeof(o.items) = 'array' then o.items else '[]'::jsonb end) it where coalesce(it->>'lp','') <> '')
                                      else coalesce(o.source,'retail') = val end))
        or (r->>'t' = 'pid' and exists (select 1 from jsonb_array_elements(case when jsonb_typeof(o.items) = 'array' then o.items else '[]'::jsonb end) it where it->>'id' = val))))
      or (r->>'t' = 'tot' and (r->>'v') ~ '^[0-9]+$' and coalesce(o.total,0) > (r->>'v')::int) then
      select e into pick from public.team_eligible(st) e
        where e is distinct from skip and e::text in (select jsonb_array_elements_text(case when jsonb_typeof(r->'uids') = 'array' then r->'uids' else jsonb_build_array(r->>'uid') end))
        order by (select count(*) from public.orders x where x.store_id = st and x.assigned_to = e and x.status = 'new'), random() limit 1;
      if pick is not null then return pick; end if;
    end if;
  end loop;
  mode := coalesce(cfg->>'mode', 'none');
  if mode = 'equal' then
    select e into pick from public.team_eligible(st) e where e is distinct from skip
      order by (select count(*) from public.orders x where x.store_id = st and x.assigned_to = e and x.status in ('new','postponed','noanswer')), random() limit 1;
  elsif mode = 'round' then
    select e into pick from public.team_eligible(st) e where e is distinct from skip
      order by (select max(x.assigned_at) from public.orders x where x.store_id = st and x.assigned_to = e) asc nulls first, random() limit 1;
  end if;
  return pick;
end $$;

create or replace function public.orders_assign() returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.assigned_to is null and coalesce(new.status,'new') = 'new' and new.store_id is not null then
    new.assigned_to := public.team_pick(new.store_id, new, null);
    if new.assigned_to is not null then new.assigned_at := now(); end if;
  end if;
  return new;
end $$;
drop trigger if exists orders_assign on public.orders;
create trigger orders_assign before insert on public.orders for each row execute function public.orders_assign();

-- owner (or the member himself taking an unassigned order) sets the assignee
create or replace function public.team_assign(oid bigint, who uuid) returns jsonb language plpgsql security definer set search_path = public as $$
declare st text := public.my_store(); o public.orders; nm text; me text;
begin
  select * into o from public.orders where id = oid and store_id = st;
  if o.id is null then raise exception 'not found'; end if;
  if public.my_role() <> 'owner' and not (public.my_role() = 'confirmer' and who = auth.uid() and o.assigned_to is null) then raise exception 'not allowed'; end if;
  if who is not null and not exists (select 1 from public.profiles p where p.id = who and (p.store_id = st or exists (select 1 from public.stores s where s.id = st and s.owner_id = p.id))) then raise exception 'bad member'; end if;
  select name into nm from public.profiles where id = who; select name into me from public.profiles where id = auth.uid();
  update public.orders set assigned_to = who, assigned_at = case when who is null then null else now() end,
    rmeta = coalesce(rmeta,'{}'::jsonb) - 'mgr',
    history = coalesce(history,'[]'::jsonb) || jsonb_build_array(jsonb_build_object('at', now(), 'what', 'assign', 'to', coalesce(nm,''), 'by', coalesce(me,'')))
  where id = oid;
  return jsonb_build_object('assigned_to', who, 'assigned_at', case when who is null then null else now() end);
end $$;

-- pull back orders nobody acted on (called when the panel loads; no cron)
create or replace function public.team_pull() returns integer language plpgsql security definer set search_path = public as $$
declare st text := public.my_store(); cfg jsonb; mins int; mx int; o public.orders; nx uuid; n int := 0; mv int;
begin
  if public.my_role() not in ('owner','confirmer') then return 0; end if;
  select data into cfg from public.team_cfg where store_id = st;
  if cfg is null or coalesce((cfg->'pull'->>'on')::boolean, false) is not true then return 0; end if;
  mins := greatest(5, coalesce((cfg->'pull'->>'min')::int, 30)); mx := greatest(1, coalesce((cfg->'pull'->>'max')::int, 3));
  for o in select * from public.orders where store_id = st and status = 'new' and assigned_to is not null
      and assigned_at < now() - make_interval(mins => mins) and coalesce(updated_at, created_at) <= assigned_at + interval '5 seconds'
      and coalesce((rmeta->>'mgr')::boolean, false) is not true for update skip locked loop
    mv := coalesce((o.rmeta->>'mv')::int, 0);
    if mv >= mx then
      update public.orders set assigned_to = null, assigned_at = null, rmeta = coalesce(rmeta,'{}'::jsonb) || jsonb_build_object('mgr', true) where id = o.id;
    else
      nx := public.team_pick(st, o, o.assigned_to);
      update public.orders set assigned_to = nx, assigned_at = case when nx is null then null else now() end,
        rmeta = coalesce(rmeta,'{}'::jsonb) || jsonb_build_object('mv', mv + 1) || case when nx is null then jsonb_build_object('mgr', true) else '{}'::jsonb end,
        history = coalesce(history,'[]'::jsonb) || jsonb_build_array(jsonb_build_object('at', now(), 'what', 'pull'))
      where id = o.id;
    end if;
    n := n + 1;
  end loop;
  return n;
end $$;

revoke all on function public.team_eligible(text) from public, anon, authenticated;
revoke all on function public.team_pick(text, public.orders, uuid) from public, anon, authenticated;
revoke all on function public.team_assign(bigint, uuid) from public, anon;
revoke all on function public.team_pull() from public, anon;
grant execute on function public.team_assign(bigint, uuid) to authenticated;
grant execute on function public.team_pull() to authenticated;
