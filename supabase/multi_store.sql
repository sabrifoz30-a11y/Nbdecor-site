-- One owner, several separate stores (e.g. wholesale + retail): each store has its own products, orders, customers,
-- settings, pixel and staff. The owner switches the store the panel works on; the shop picks the store from ?s=<id>.
create or replace function public.my_stores() returns jsonb language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object('id', s.id, 'name', coalesce(st.data->>'name', s.name), 'mode', coalesce(st.data->>'shopMode','wholesale'),
           'current', s.id = public.my_store(), 'products', (select count(*) from public.products p where p.store_id = s.id),
           'orders', (select count(*) from public.orders o where o.store_id = s.id)) order by s.created_at), '[]')
  from public.stores s left join public.settings st on st.store_id = s.id where s.owner_id = auth.uid()
$$;

create or replace function public.switch_store(st text) returns void language plpgsql security definer set search_path = public as $$
begin
  if not exists (select 1 from public.stores where id = st and owner_id = auth.uid()) then raise exception 'not your store'; end if;
  update public.profiles set store_id = st where id = auth.uid();
end $$;

-- new retail store, copying delivery setup (companies, prices, communes, delivery tokens) and categories from the current store
create or replace function public.create_store(slug text, nm text, mode text default 'retail') returns text language plpgsql security definer set search_path = public as $$
declare cur text := public.my_store(); src jsonb;
begin
  if public.my_role() <> 'owner' or not exists (select 1 from public.stores where id = cur and owner_id = auth.uid()) then raise exception 'not allowed'; end if;
  slug := lower(trim(slug));
  if slug !~ '^[a-z0-9][a-z0-9-]{2,29}$' then raise exception 'bad slug'; end if;
  if exists (select 1 from public.stores where id = slug) then raise exception 'slug taken'; end if;
  if coalesce(trim(nm),'') = '' then raise exception 'no name'; end if;
  if mode not in ('retail','wholesale') then raise exception 'bad mode'; end if;
  if (select count(*) from public.stores where owner_id = auth.uid()) >= 5 then raise exception 'too many stores'; end if;
  select data into src from public.settings where store_id = cur;
  insert into public.stores(id, name, owner_id, status) values (slug, trim(nm), auth.uid(), 'active');
  insert into public.settings(store_id, data) values (slug, jsonb_strip_nulls(jsonb_build_object(
    'name', trim(nm), 'shopMode', mode, 'phone', src->>'phone', 'cats', coalesce(src->'cats','["منتجات"]'::jsonb),
    'shipping', src->'shipping', 'domain', src->>'domain')));
  insert into public.communes(store_id, company_id, wilaya, name, postal, desk, name_ar)
    select slug, company_id, wilaya, name, postal, desk, name_ar from public.communes where store_id = cur;
  insert into public.secrets(store_id, key, value, updated_at)
    select slug, key, value, now() from public.secrets where store_id = cur and key like 'carrier:%';
  return slug;
end $$;

-- copy products from another store of the same owner into the current store (new ids; refs already present are skipped)
create or replace function public.copy_products(src text) returns int language plpgsql security definer set search_path = public as $$
declare cur text := public.my_store(); n int;
begin
  if public.my_role() <> 'owner' or not exists (select 1 from public.stores where id = src and owner_id = auth.uid())
     or not exists (select 1 from public.stores where id = cur and owner_id = auth.uid()) or src = cur then raise exception 'not allowed'; end if;
  with c as (select p.*, 'p'||substr(md5(random()::text||p.id),1,12) nid from public.products p where p.store_id = src
             and not exists (select 1 from public.products q where q.store_id = cur and q.ref = p.ref))
  insert into public.products(id, ref, cat, sort_ref, data, updated_at, store_id)
    select nid, ref, cat, sort_ref, (data - 'rprice' - 'chanHide') || jsonb_build_object('id', nid), now(), cur from c;
  get diagnostics n = row_count;
  return n;
end $$;
revoke all on function public.my_stores() from public, anon;
revoke all on function public.switch_store(text) from public, anon;
revoke all on function public.create_store(text, text, text) from public, anon;
revoke all on function public.copy_products(text) from public, anon;
grant execute on function public.my_stores() to authenticated;
grant execute on function public.switch_store(text) to authenticated;
grant execute on function public.create_store(text, text, text) to authenticated;
grant execute on function public.copy_products(text) to authenticated;
