-- Publish a product to the store's Telegram channel with the store's own bot.
-- One image -> sendPhoto; 2..10 images -> sendMediaGroup (album, caption on the first photo).
drop function if exists public.tg_publish(text, text);
create or replace function public.tg_publish(cap text, img text, imgs jsonb default null) returns bigint language plpgsql security definer set search_path = public as $$
declare st text := public.my_store(); s jsonb; ch text; rid bigint; media jsonb; re text := '^https://(zlrqyramobfdyqikugut\.supabase\.co/storage/v1/object/public/|styledecordz\.store/images/)[A-Za-z0-9_./%-]+$';
begin
  if public.my_role() <> 'owner' then raise exception 'not allowed'; end if;
  select data into s from public.settings where store_id = st;
  ch := nullif(trim(coalesce(s->>'tgPub','')), '');
  if ch is null then raise exception 'no channel'; end if;
  if ch !~ '^(@[A-Za-z][A-Za-z0-9_]{3,31}|-100[0-9]{5,15})$' then raise exception 'bad channel'; end if;
  if (select count(*) from public.tg_requests where store_id = st and kind = 'pub' and created_at > now() - interval '1 minute') >= 20 then raise exception 'too fast'; end if;
  cap := left(coalesce(cap, ''), 1024);
  img := nullif(trim(coalesce(img, '')), '');
  if imgs is not null and jsonb_typeof(imgs) = 'array' and jsonb_array_length(imgs) > 1 then
    if jsonb_array_length(imgs) > 10 then raise exception 'too many images'; end if;
    if exists (select 1 from jsonb_array_elements(imgs) e where jsonb_typeof(e) <> 'string' or (e #>> '{}') !~ re) then raise exception 'bad image'; end if;
    select jsonb_agg(case when o = 1 then jsonb_build_object('type','photo','media',u,'caption',cap) else jsonb_build_object('type','photo','media',u) end order by o)
      into media from jsonb_array_elements_text(imgs) with ordinality t(u, o);
    rid := public.tg_post(st, 'sendMediaGroup', jsonb_build_object('chat_id', ch, 'media', media));
  elsif img is not null or (imgs is not null and jsonb_typeof(imgs) = 'array' and jsonb_array_length(imgs) = 1) then
    img := coalesce(img, imgs->>0);
    if img !~ re then raise exception 'bad image'; end if;
    rid := public.tg_post(st, 'sendPhoto', jsonb_build_object('chat_id', ch, 'photo', img, 'caption', cap));
  else
    if length(trim(cap)) = 0 then raise exception 'empty'; end if;
    rid := public.tg_post(st, 'sendMessage', jsonb_build_object('chat_id', ch, 'text', cap, 'disable_web_page_preview', true));
  end if;
  if rid is null then raise exception 'no token'; end if;
  insert into public.tg_requests(rid, store_id, kind) values (rid, st, 'pub');
  return rid;
end $$;
revoke all on function public.tg_publish(text, text, jsonb) from public, anon;
grant execute on function public.tg_publish(text, text, jsonb) to authenticated;
