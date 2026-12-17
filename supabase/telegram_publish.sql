-- Publish a product (photo + caption) to the store's Telegram channel with the store's own bot.
create or replace function public.tg_publish(cap text, img text) returns bigint language plpgsql security definer set search_path = public as $$
declare st text := public.my_store(); s jsonb; ch text; rid bigint;
begin
  if public.my_role() <> 'owner' then raise exception 'not allowed'; end if;
  select data into s from public.settings where store_id = st;
  ch := nullif(trim(coalesce(s->>'tgPub','')), '');
  if ch is null then raise exception 'no channel'; end if;
  if ch !~ '^(@[A-Za-z][A-Za-z0-9_]{3,31}|-100[0-9]{5,15})$' then raise exception 'bad channel'; end if;
  if (select count(*) from public.tg_requests where store_id = st and kind = 'pub' and created_at > now() - interval '1 minute') >= 20 then raise exception 'too fast'; end if;
  cap := left(coalesce(cap, ''), 1024);
  img := nullif(trim(coalesce(img, '')), '');
  if img is not null then
    if img !~ '^https://(zlrqyramobfdyqikugut\.supabase\.co/storage/v1/object/public/|styledecordz\.store/images/)[A-Za-z0-9_./%-]+$' then raise exception 'bad image'; end if;
    rid := public.tg_post(st, 'sendPhoto', jsonb_build_object('chat_id', ch, 'photo', img, 'caption', cap));
  else
    if length(trim(cap)) = 0 then raise exception 'empty'; end if;
    rid := public.tg_post(st, 'sendMessage', jsonb_build_object('chat_id', ch, 'text', cap, 'disable_web_page_preview', true));
  end if;
  if rid is null then raise exception 'no token'; end if;
  insert into public.tg_requests(rid, store_id, kind) values (rid, st, 'pub');
  return rid;
end $$;
revoke all on function public.tg_publish(text, text) from public, anon;
grant execute on function public.tg_publish(text, text) to authenticated;
