-- Spam hold: an order with fraud signals is kept out of the team's list and of ad/Telegram events.
-- Level per store in settings.data.spam.level: off | std (default: bot, device, blacklist) | strict (any signal).
CREATE OR REPLACE FUNCTION public.order_held(o public.orders)
 RETURNS boolean LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path TO 'public'
AS $f$
declare lv text;
begin
  if o.flags is null or jsonb_typeof(o.flags) <> 'array' or jsonb_array_length(o.flags) = 0 then return false; end if;
  if coalesce(o.source,'') = 'manual' then return false; end if;
  if coalesce((o.rmeta->>'notspam')::boolean, false) then return false; end if;
  select coalesce(data->'spam'->>'level','std') into lv from public.settings where store_id = o.store_id;
  if lv = 'off' then return false; end if;
  if lv = 'strict' then return exists (select 1 from jsonb_array_elements(o.flags) x where x->>'k' <> 'dup'); end if;
  return exists (select 1 from jsonb_array_elements(o.flags) x where x->>'k' in ('bot','device','black'));
end $f$;


CREATE OR REPLACE FUNCTION public.capi_purchase()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions'
AS $function$
declare tok text; s jsonb; px text; ph text; body jsonb; rid bigint; nm text;
begin
  if new.source = 'manual' then return new; end if;
  if public.order_held(new) then return new; end if;
  select value into tok from public.secrets where store_id = new.store_id and key = 'fb_capi_token';
  select data into s from public.settings where store_id = new.store_id;
  px := regexp_replace(coalesce(s->>'fbPixel',''), '\D', '', 'g');
  if tok is null or px = '' or coalesce(s->>'fbPixelOn','true') = 'false' then return new; end if;
  ph := regexp_replace(coalesce(new.customer->>'phone',''), '\D', '', 'g');
  if left(ph,2) = '00' then ph := substr(ph,3); end if;
  if left(ph,1) = '0' then ph := '213' || substr(ph,2); end if;
  nm := lower(trim(split_part(coalesce(new.customer->>'name',''), ' ', 1)));
  body := jsonb_build_object('data', jsonb_build_array(jsonb_build_object(
    'event_name','Purchase','event_time', extract(epoch from now())::bigint,'event_id','order-'||new.id,'action_source','website',
    'event_source_url', coalesce(s->>'shopUrl','https://styledecordz.store/'),
    'user_data', jsonb_strip_nulls(jsonb_build_object('ph', case when ph<>'' then jsonb_build_array(public.sha(ph)) end, 'fn', case when nm<>'' then jsonb_build_array(public.sha(nm)) end, 'country', jsonb_build_array(public.sha('dz')))),
    'custom_data', jsonb_build_object('value', new.total, 'currency','DZD','order_id', new.id::text,'num_items',(select coalesce(sum((i->>'qty')::int),0) from jsonb_array_elements(new.items) i),
       'content_ids',(select coalesce(jsonb_agg(i->>'ref'),'[]'::jsonb) from jsonb_array_elements(new.items) i),'content_type','product'))));
  if coalesce(s->>'fbTestCode','') <> '' then body := body || jsonb_build_object('test_event_code', s->>'fbTestCode'); end if;
  select net.http_post(url := 'https://graph.facebook.com/v21.0/'||px||'/events?access_token='||tok, body := body, headers := '{"Content-Type":"application/json"}'::jsonb) into rid;
  insert into public.capi_log(store_id, order_id, request_id) values (new.store_id, new.id, rid);
  return new;
exception when others then return new;
end $function$
;

CREATE OR REPLACE FUNCTION public.tg_new_order()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare s jsonb;
begin
  if coalesce(new.source,'') = 'manual' then return new; end if;
  if public.order_held(new) then return new; end if;
  select data into s from public.settings where store_id = new.store_id;
  if coalesce(s->>'tgChat','') = '' or coalesce(s->>'tgOn','true') = 'false' then return new; end if;
  perform public.tg_post(new.store_id, 'sendMessage', jsonb_build_object('chat_id', s->>'tgChat', 'text', public.tg_order_text(new), 'disable_web_page_preview', true));
  return new;
exception when others then return new;  -- never block an order because of Telegram
end $function$
;

CREATE OR REPLACE FUNCTION public.tiktok_purchase()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions'
AS $function$
declare tok text; s jsonb; px text; ph text; body jsonb; rid bigint;
begin
  if new.source = 'manual' then return new; end if;
  if public.order_held(new) then return new; end if;
  select value into tok from public.secrets where store_id = new.store_id and key = 'tt_events_token';
  select data into s from public.settings where store_id = new.store_id;
  px := regexp_replace(coalesce(s->>'ttPixel',''), '[^A-Za-z0-9]', '', 'g');
  if tok is null or px = '' or coalesce(s->>'ttPixelOn','true') = 'false' then return new; end if;
  ph := regexp_replace(coalesce(new.customer->>'phone',''), '\D', '', 'g');
  if left(ph,2) = '00' then ph := substr(ph,3); end if;
  if left(ph,1) = '0' then ph := '213' || substr(ph,2); end if;
  body := jsonb_build_object('event_source','web','event_source_id',px,'data', jsonb_build_array(jsonb_build_object(
    'event','CompletePayment','event_time', extract(epoch from now())::bigint,'event_id','order-'||new.id,
    'user', jsonb_strip_nulls(jsonb_build_object('phone', case when ph<>'' then public.sha('+'||ph) end, 'external_id', case when ph<>'' then public.sha(ph) end)),
    'page', jsonb_build_object('url', coalesce(s->>'shopUrl','https://styledecordz.store/')),
    'properties', jsonb_build_object('value', new.total, 'currency','DZD','order_id', new.id::text,'content_type','product',
       'contents',(select coalesce(jsonb_agg(jsonb_build_object('content_id',i->>'ref','content_name',i->>'ref','quantity',coalesce((i->>'qty')::int,1),'price',coalesce((i->>'price')::numeric,0))),'[]'::jsonb) from jsonb_array_elements(new.items) i)))));
  if coalesce(s->>'ttTestCode','') <> '' then body := body || jsonb_build_object('test_event_code', s->>'ttTestCode'); end if;
  select net.http_post(url := 'https://business-api.tiktok.com/open_api/v1.3/event/track/', body := body,
    headers := jsonb_build_object('Content-Type','application/json','Access-Token',tok)) into rid;
  insert into public.capi_log(store_id, order_id, request_id, platform) values (new.store_id, new.id, rid, 'tiktok');
  return new;
exception when others then return new;
end $function$
;