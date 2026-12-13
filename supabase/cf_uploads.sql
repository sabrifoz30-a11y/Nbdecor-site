-- Photos customers attach to a product's custom field (e.g. the picture to print): public bucket, anyone may upload
-- small images into <store>/..., file names are random.
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('cfup', 'cfup', true, 6291456, array['image/jpeg','image/png','image/webp'])
on conflict (id) do update set public = true, file_size_limit = 6291456, allowed_mime_types = array['image/jpeg','image/png','image/webp'];
create or replace function public.cf_path_ok(p text) returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.stores s where s.id = split_part(p, '/', 1)) and p ~ '^[a-z0-9-]+/[a-z0-9]{6,40}\.(jpg|png|webp)$'
$$;
grant execute on function public.cf_path_ok(text) to anon, authenticated;
drop policy if exists "customers upload field photos" on storage.objects;
create policy "customers upload field photos" on storage.objects for insert to anon, authenticated
  with check (bucket_id = 'cfup' and public.cf_path_ok(name));
drop policy if exists "read field photos" on storage.objects;
create policy "read field photos" on storage.objects for select to anon, authenticated using (bucket_id = 'cfup');
