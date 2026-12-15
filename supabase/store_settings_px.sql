-- إعدادات المتجر: Snapchat CAPI + أحداث ميتا عند تغيّر حالة الطلبية
create or replace function public.set_secret(k text, v text)
returns void language plpgsql security definer set search_path to 'public' as $$
declare st text := public.my_store();
begin
  if public.my_role() <> 'owner' then raise exception 'not allowed'; end if;
  if not (k in ('fb_capi_token','tt_events_token','tg_bot_token','snap_capi_token') or k ~ '^carrier:[a-z0-9_-]{1,40}$') then raise exception 'unknown key'; end if;
  if v is null or length(trim(v)) = 0 then delete from public.secrets where store_id = st and key = k;
  else insert into public.secrets(store_id, key, value, updated_at) values (st, k, trim(v), now()) on conflict (store_id, key) do update set value = excluded.value, updated_at = now(); end if;
end $$;

-- سناب شات: PURCHASE عند الطلب
create or replace function public.snap_purchase()
returns trigger language plpgsql security definer set search_path to 'public','extensions' as $$
declare tok text; s jsonb; px text; ph text; body jsonb; rid bigint;
begin
  if new.source = 'manual' then return new; end if;
  if public.order_held(new) then return new; end if;
  select value into tok from public.secrets where store_id = new.store_id and key = 'snap_capi_token';
  select data into s from public.settings where store_id = new.store_id;
  px := regexp_replace(coalesce(s->>'snapPixel',''), '[^A-Za-z0-9-]', '', 'g');
  if tok is null or px = '' or coalesce(s->>'snapOn','true') = 'false' then return new; end if;
  ph := regexp_replace(coalesce(new.customer->>'phone',''), '\D', '', 'g');
  if left(ph,2) = '00' then ph := substr(ph,3); end if;
  if left(ph,1) = '0' then ph := '213' || substr(ph,2); end if;
  body := jsonb_build_object('data', jsonb_build_array(jsonb_build_object(
    'event_name','PURCHASE','action_source','WEBSITE','event_time', extract(epoch from now())::bigint,'event_id','order-'||new.id,
    'event_source_url', coalesce(s->>'shopUrl','https://styledecordz.store/'),
    'user_data', jsonb_strip_nulls(jsonb_build_object('ph', case when ph<>'' then jsonb_build_array(public.sha(ph)) end, 'country', jsonb_build_array(public.sha('dz')))),
    'custom_data', jsonb_build_object('value', new.total, 'currency','DZD','order_id', new.id::text,
       'content_ids',(select coalesce(jsonb_agg(i->>'ref'),'[]'::jsonb) from jsonb_array_elements(new.items) i)))));
  select net.http_post(url := 'https://tr.snapchat.com/v3/'||px||'/events?access_token='||tok, body := body, headers := '{"Content-Type":"application/json"}'::jsonb) into rid;
  insert into public.capi_log(store_id, order_id, request_id, platform) values (new.store_id, new.id, rid, 'snap');
  return new;
exception when others then return new;
end $$;
drop trigger if exists orders_snap on public.orders;
create trigger orders_snap after insert on public.orders for each row execute function public.snap_purchase();

-- ميتا: OrderConfirmed / OrderDelivered / OrderReturned عند تغيّر الحالة (حسب الأزرار في الإعدادات)
create or replace function public.capi_status()
returns trigger language plpgsql security definer set search_path to 'public','extensions' as $$
declare tok text; s jsonb; px text; ph text; body jsonb; rid bigint; ev text; flag text;
begin
  if new.status is not distinct from old.status then return new; end if;
  if new.status = 'confirmed' then ev := 'OrderConfirmed'; flag := 'fbTrackConf';
  elsif new.status = 'delivered' then ev := 'OrderDelivered'; flag := 'fbTrackDel';
  elsif new.status = 'returned' then ev := 'OrderReturned'; flag := 'fbTrackRet';
  else return new; end if;
  select data into s from public.settings where store_id = new.store_id;
  if coalesce(s->>flag,'false') <> 'true' then return new; end if;
  select value into tok from public.secrets where store_id = new.store_id and key = 'fb_capi_token';
  px := regexp_replace(coalesce(s->>'fbPixel',''), '\D', '', 'g');
  if tok is null or px = '' or coalesce(s->>'fbPixelOn','true') = 'false' then return new; end if;
  ph := regexp_replace(coalesce(new.customer->>'phone',''), '\D', '', 'g');
  if left(ph,2) = '00' then ph := substr(ph,3); end if;
  if left(ph,1) = '0' then ph := '213' || substr(ph,2); end if;
  body := jsonb_build_object('data', jsonb_build_array(jsonb_build_object(
    'event_name',ev,'event_time', extract(epoch from now())::bigint,'event_id',lower(ev)||'-'||new.id,'action_source','system_generated',
    'user_data', jsonb_strip_nulls(jsonb_build_object('ph', case when ph<>'' then jsonb_build_array(public.sha(ph)) end, 'country', jsonb_build_array(public.sha('dz')))),
    'custom_data', jsonb_build_object('value', new.total, 'currency','DZD','order_id', new.id::text))));
  if coalesce(s->>'fbTestCode','') <> '' then body := body || jsonb_build_object('test_event_code', s->>'fbTestCode'); end if;
  select net.http_post(url := 'https://graph.facebook.com/v21.0/'||px||'/events?access_token='||tok, body := body, headers := '{"Content-Type":"application/json"}'::jsonb) into rid;
  insert into public.capi_log(store_id, order_id, request_id, platform) values (new.store_id, new.id, rid, 'meta-'||lower(ev));
  return new;
exception when others then return new;
end $$;
drop trigger if exists orders_capi_status on public.orders;
create trigger orders_capi_status after update of status on public.orders for each row execute function public.capi_status();
