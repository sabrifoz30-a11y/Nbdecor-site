-- Store image library: every uploaded image is listed here (per store) so it can be reused in products.
create table if not exists public.media(
  id bigserial primary key, store_id text not null default public.my_store(), url text not null, path text,
  name text, size int, w int, h int, created_at timestamptz not null default now(), unique(store_id, url));
alter table public.media enable row level security;
drop policy if exists "owner reads media" on public.media;
create policy "owner reads media" on public.media for select using (store_id = public.my_store() and public.my_role() = 'owner');
drop policy if exists "owner adds media" on public.media;
create policy "owner adds media" on public.media for insert with check (store_id = public.my_store() and public.my_role() = 'owner');
drop policy if exists "owner deletes media" on public.media;
create policy "owner deletes media" on public.media for delete using (store_id = public.my_store() and public.my_role() = 'owner');
-- the owner may delete their store's product photos from storage
drop policy if exists "owner deletes product photos" on storage.objects;
create policy "owner deletes product photos" on storage.objects for delete using (bucket_id = 'products' and public.path_store(name) = public.my_store() and public.my_role() = 'owner');
