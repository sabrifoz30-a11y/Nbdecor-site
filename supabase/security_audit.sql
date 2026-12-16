-- =====================================================================
-- Security audit fixes (2026-12-16). Idempotent: safe to run again.
-- =====================================================================

-- 1) Store settings: the shop gets a cleaned copy; the table itself is staff-only.
create or replace function public.public_settings(st text) returns jsonb
language sql stable security definer set search_path = public as $$
  select (s.data - array['fraud','tgChat','tgChatTitle','tgOn','fbTestCode','cstat','creasons','crReq','lblOn','locs','stockAt','rthh','team','spam'])
         || case when jsonb_typeof(s.data->'spam') = 'object' and s.data->'spam' ? 'attackUntil'
                 then jsonb_build_object('spam', jsonb_build_object('attackUntil', s.data->'spam'->'attackUntil')) else '{}'::jsonb end
  from public.settings s where s.store_id = st
$$;
revoke all on function public.public_settings(text) from public;
grant execute on function public.public_settings(text) to anon, authenticated;

drop policy if exists "read settings" on public.settings;
drop policy if exists "staff read settings" on public.settings;
create policy "staff read settings" on public.settings for select
  using (store_id = public.my_store() and public.my_role() not in ('anon','pending'));

-- 2) Stores: hide owner_id and plan from the public API.
revoke select on public.stores from anon, authenticated;
grant select (id, name, status, created_at) on public.stores to anon, authenticated;

-- 3) Hidden products: disabled ("pending") accounts no longer see them.
drop policy if exists "read products" on public.products;
create policy "read products" on public.products for select
  using (coalesce(data->>'hidden','false') <> 'true' or (store_id = public.my_store() and public.my_role() not in ('anon','pending')));

-- 4) Customer upload bucket: files stay readable by their (random) URL, but nobody can list them.
drop policy if exists "read field photos" on storage.objects;
-- Product photos bucket: images only, 10 MB max.
update storage.buckets set allowed_mime_types = array['image/jpeg','image/png','image/webp','image/gif'], file_size_limit = 10485760 where id = 'products';

-- 5) Internal / trigger functions must not be callable from the public API.
do $$ declare f text; begin
  foreach f in array array['abandoned_mark_ordered()','capi_purchase()','capi_status()','cost_hist()','customer_from_order()','handle_new_user()',
    'orders_assign()','orders_spam_rules()','rls_auto_enable()','snap_purchase()','tg_new_order()','tiktok_purchase()','order_held(public.orders)',
    'team_pick(text, public.orders, uuid)','team_eligible(text)','tg_post(text, text, jsonb)','tg_order_text(public.orders)','communes_ar()'] loop
    execute format('revoke execute on function public.%s from public, anon, authenticated', f);
  end loop;
  -- staff-only functions: no anonymous access
  execute 'revoke execute on function public.retail_ship(bigint, text) from public, anon';
  execute 'revoke execute on function public.ab_reach(text) from public, anon';
end $$;

-- 6) Fixed search_path on helper functions (advisor: function_search_path_mutable).
alter function public.sha(text) set search_path = public, extensions;
alter function public.staff_login_email(text) set search_path = public;
alter function public.norm_phone(text) set search_path = public;
alter function public.com_norm(text) set search_path = public;
alter function public.com_ar(text, text, integer) set search_path = public;
alter function public.communes_ar() set search_path = public;
alter function public.dz_phone(text) set search_path = public;
alter function public.tg_money(numeric) set search_path = public;
alter function public.item_price(jsonb, jsonb) set search_path = public;
alter function public.carrier_track_map(text) set search_path = public;
alter function public.ship_rates(jsonb) set search_path = public;

-- 7) Public order input is cleaned before it is stored (no HTML, item names from the catalog, https images only).
create or replace function public.orders_sanitize() returns trigger language plpgsql security definer set search_path = public as $$
declare k text; c jsonb := '{}'::jsonb; it jsonb; o jsonb; its jsonb := '[]'::jsonb; nm text; v jsonb;
begin
  if coalesce(new.source,'') not in ('web','retail') then return new; end if;
  if jsonb_typeof(new.customer) = 'object' then
    for k, v in select * from jsonb_each(new.customer) loop
      c := c || jsonb_build_object(k, case when jsonb_typeof(v) = 'string' then to_jsonb(left(translate(v #>> '{}', '<>', ''), 600)) else v end);
    end loop;
    new.customer := c;
  end if;
  if jsonb_typeof(new.items) = 'array' then
    for it in select * from jsonb_array_elements(new.items) loop
      o := '{}'::jsonb;
      for k in select unnest(array['id','ref','color','x','qty','price','carton','ab','lp']) loop
        if it ? k then o := o || jsonb_build_object(k, it->k); end if;
      end loop;
      select p.data->>'name' into nm from public.products p where p.id = it->>'id' and p.store_id = new.store_id;
      if coalesce(nm,'') <> '' then o := o || jsonb_build_object('name', nm); end if;
      if (it->>'img') ~ '^https://[^<>"'' ]+$' then o := o || jsonb_build_object('img', it->'img'); end if;
      if jsonb_typeof(it->'note') = 'string' then o := o || jsonb_build_object('note', left(translate(it->>'note','<>',''),500)); end if;
      if jsonb_typeof(it->'variant') = 'array' then
        o := o || jsonb_build_object('variant', (select coalesce(jsonb_agg(to_jsonb(left(translate(x #>> '{}','<>',''),200))),'[]'::jsonb) from jsonb_array_elements(it->'variant') x where jsonb_typeof(x) = 'string'));
      end if;
      if jsonb_typeof(it->'cf') = 'object' then
        o := o || jsonb_build_object('cf', (select coalesce(jsonb_object_agg(left(translate(e.key,'<>',''),100), left(translate(e.value #>> '{}','<>',''),500)),'{}'::jsonb) from jsonb_each(it->'cf') e));
      end if;
      if jsonb_typeof(it->'cfimg') = 'object' then
        o := o || jsonb_build_object('cfimg', (select coalesce(jsonb_object_agg(left(translate(e.key,'<>',''),100), e.value),'{}'::jsonb) from jsonb_each(it->'cfimg') e where (e.value #>> '{}') ~ '^https://[^<>"'' ]+$'));
      end if;
      its := its || jsonb_build_array(o);
    end loop;
    new.items := its;
  end if;
  return new;
end $$;
revoke execute on function public.orders_sanitize() from public, anon, authenticated;
drop trigger if exists orders_sanitize on public.orders;
create trigger orders_sanitize before insert on public.orders for each row execute function public.orders_sanitize();

create or replace function public.abandoned_sanitize() returns trigger language plpgsql security definer set search_path = public as $$
declare k text; v jsonb; c jsonb := '{}'::jsonb;
begin
  if jsonb_typeof(new.customer) = 'object' then
    for k, v in select * from jsonb_each(new.customer) loop
      c := c || jsonb_build_object(k, case when jsonb_typeof(v) = 'string' then to_jsonb(left(translate(v #>> '{}', '<>', ''), 600)) else v end);
    end loop;
    new.customer := c;
  end if;
  return new;
end $$;
revoke execute on function public.abandoned_sanitize() from public, anon, authenticated;
drop trigger if exists abandoned_sanitize on public.abandoned_carts;
create trigger abandoned_sanitize before insert or update on public.abandoned_carts for each row execute function public.abandoned_sanitize();

-- 8) Orders: size limits + flood guard (30 orders / 10 min from one IP per store), staff passwords >= 8.
CREATE OR REPLACE FUNCTION public.place_order(customer jsonb, items jsonb, store text DEFAULT 'nbdecor'::text)
 RETURNS bigint
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare oid bigint; tot numeric := 0; fr jsonb; fl jsonb := '[]'::jsonb; v_ip text; v_dev text; ph text; hp text; ft numeric; prev public.orders; dh int; n int; nm text; it jsonb; sf jsonb; pcs int := 0; mq int; p jsonb; pr numeric; q int; fixed jsonb := '[]'::jsonb; ct int; sh jsonb; comp jsonb; retail boolean := false; vk text; ve jsonb; abv jsonb;
begin
  -- security: size limits and a flood guard (see supabase/security_audit.sql)
  if customer is null or jsonb_typeof(customer) <> 'object' or length(customer::text) > 4000 then raise exception 'bad customer'; end if;
  if length(coalesce(items::text,'')) > 200000 then raise exception 'bad items'; end if;
  begin v_ip := split_part(coalesce(current_setting('request.headers', true)::json->>'x-forwarded-for',''), ',', 1); exception when others then v_ip := null; end;
  v_ip := nullif(trim(v_ip),'');
  if v_ip is not null and (select count(*) from public.orders o where o.store_id = store and o.ip = v_ip and o.created_at > now() - interval '10 minutes') >= 30 then raise exception 'too many orders'; end if;
  if not exists (select 1 from public.stores where id = store and status <> 'suspended') then raise exception 'unknown store'; end if;
  if coalesce(trim(customer->>'name'),'') = '' then raise exception 'missing customer info'; end if;
  if public.dz_phone(customer->>'phone') is null then raise exception 'bad phone'; end if;
  ph := public.dz_phone(customer->>'phone');
  customer := customer || jsonb_build_object('phone', ph);
  hp := nullif(trim(coalesce(customer->>'_hp','')),''); ft := case when (customer->>'_ft') ~ '^[0-9]+(\.[0-9]+)?$' then (customer->>'_ft')::numeric end;
  v_dev := case when (customer->>'_dev') ~ '^[a-z0-9]{8,40}$' then customer->>'_dev' end;
  customer := customer - '_hp' - '_ft' - '_dev';
  begin v_ip := split_part(coalesce(current_setting('request.headers', true)::json->>'x-forwarded-for',''), ',', 1); exception when others then v_ip := null; end;
  v_ip := nullif(trim(v_ip),'');
  retail := coalesce((select data->>'shopMode' from public.settings where store_id = store),'') = 'retail';
  if items is null or jsonb_typeof(items) <> 'array' or jsonb_array_length(items) = 0 or jsonb_array_length(items) > 300 then raise exception 'bad items'; end if;
  for it in select * from jsonb_array_elements(items) loop
    select data into p from public.products where id = it->>'id' and store_id = store;
    if p is null or coalesce(p->>'hidden','false') = 'true' then raise exception 'unknown product %', coalesce(it->>'ref',''); end if;
    q := case when (it->>'qty') ~ '^[0-9]+$' then (it->>'qty')::int else 0 end;
    if q < 1 or q > 100000 then raise exception 'bad qty'; end if;
    if retail then
      pr := case when (p->>'rprice') ~ '^[0-9.]+$' and (p->>'rprice')::numeric > 0 then (p->>'rprice')::numeric else public.item_price(p, it - 'carton') end;
      it := it - 'carton';
      vk := concat_ws(' / ', nullif(it->>'color',''), nullif(it->'x'->>'0',''), nullif(it->'x'->>'1',''), nullif(it->'x'->>'2',''));
      ve := case when jsonb_typeof(p->'vars') = 'object' then p->'vars'->vk end;
      -- A/B price test: the visitor's variant price (only for a running test on this product)
      abv := null;
      if jsonb_typeof(it->'ab') = 'object' then
        select v into abv from public.settings s, jsonb_array_elements(case when jsonb_typeof(s.data->'ab') = 'array' then s.data->'ab' else '[]'::jsonb end) t,
          jsonb_array_elements(case when jsonb_typeof(t->'vs') = 'array' then t->'vs' else '[]'::jsonb end) v
          where s.store_id = store and t->>'id' = it->'ab'->>'t' and t->>'st' = 'run' and t->>'pid' = it->>'id' and v->>'k' = it->'ab'->>'v' limit 1;
        if abv is null then it := it - 'ab';
        else it := jsonb_set(it, '{ab}', jsonb_build_object('t', it->'ab'->>'t', 'v', it->'ab'->>'v'));
          if (abv->>'p') ~ '^[0-9]+(\.[0-9]+)?$' and (abv->>'p')::numeric > 0 then pr := (abv->>'p')::numeric; end if;
        end if;
      else it := it - 'ab';
      end if;
      if ve is not null then
        if coalesce(ve->>'off','false') = 'true' then raise exception 'variant off %', coalesce(p->>'ref',''); end if;
        if (ve->>'p') ~ '^[0-9]+(\.[0-9]+)?$' and (ve->>'p')::numeric > 0 then pr := (ve->>'p')::numeric; end if;
      end if;
      if it ? 'ab' and abv is not null and jsonb_typeof(abv->'vp') = 'object' and (abv->'vp'->>vk) ~ '^[0-9]+(\.[0-9]+)?$' and (abv->'vp'->>vk)::numeric > 0 then pr := (abv->'vp'->>vk)::numeric; end if;
      if (p->>'qmin') ~ '^[0-9]+$' and q < (p->>'qmin')::int then raise exception 'qty rule %', coalesce(p->>'ref',''); end if;
      if (p->>'qmax') ~ '^[0-9]+$' and (p->>'qmax')::int > 0 and q > (p->>'qmax')::int then raise exception 'qty rule %', coalesce(p->>'ref',''); end if;
    else
      pr := public.item_price(p, it);
    end if;
    if pr is null or pr <= 0 then raise exception 'no price %', coalesce(it->>'ref',''); end if;
    ct := case when coalesce((it->>'carton')::numeric,0) > 1 then (p->'carton'->>'qty')::int end;
    fixed := fixed || jsonb_build_array(it || jsonb_build_object('qty', q, 'price', pr, 'ref', p->>'ref') || case when ct is not null then jsonb_build_object('carton', ct) else '{}'::jsonb end);
    tot := tot + pr * q;
    pcs := pcs + q * coalesce(ct, 1);
  end loop;
  select case when retail then coalesce(nullif(data->>'rMinQty','')::int, 1) else coalesce(nullif(data->>'minQty','')::int, 10) end, data->'shipping' into mq, sh from public.settings where store_id = store;
  if pcs < coalesce(mq,10) then raise exception 'min quantity'; end if;
  -- the default delivery company must serve this wilaya (when it has a price list)
  select c into comp from jsonb_array_elements(coalesce(sh->'companies','[]'::jsonb)) c where c->>'id' = coalesce(sh->>'def','') limit 1;
  if comp is null then select c into comp from jsonb_array_elements(coalesce(sh->'companies','[]'::jsonb)) c limit 1; end if;
  sf := public.ship_fee(customer, store);
  if jsonb_typeof(public.ship_rates(sh)) = 'object' and public.ship_rates(sh) <> '{}'::jsonb and (sf->>'fee' is null or coalesce((sf->>'off')::boolean,false)) then
    raise exception 'no delivery';
  end if;
  select coalesce(data->'fraud','{}'::jsonb) into fr from public.settings where store_id = store;
  dh := coalesce(nullif(fr->>'dupHours','')::int, 24);
  -- 1) same phone again within the window: keep one order (no duplicate), note the new request on it
  if dh > 0 then
    select * into prev from public.orders o where o.store_id = store and public.dz_phone(o.customer->>'phone') = ph and o.status <> 'cancelled'
      and o.created_at > now() - make_interval(hours => dh) order by o.id desc limit 1;
    if found then
      if prev.status in ('new','confirming') then
        update public.orders set updated_at = now(),
          flags = coalesce(orders.flags,'[]'::jsonb) || jsonb_build_array(jsonb_build_object('k','dup','at',now(),
            't', case when (select string_agg((x->>'ref')||'×'||(x->>'qty'), ',' order by x->>'ref') from jsonb_array_elements(fixed) x)
                          = (select string_agg((x->>'ref')||'×'||(x->>'qty'), ',' order by x->>'ref') from jsonb_array_elements(prev.items) x)
                      then 'أعاد الزبون إرسال نفس الطلبية'
                      else 'أرسل الزبون طلبية أخرى: '||(select string_agg((x->>'ref')||' ×'||(x->>'qty'), '، ') from jsonb_array_elements(fixed) x)||' ('||public.tg_money(tot)||')' end)),
          history = orders.history || jsonb_build_array(jsonb_build_object('at', now(), 'what', 'resent', 'items', fixed, 'total', tot))
        where id = prev.id;
        return prev.id;
      end if;
      fl := fl || jsonb_build_array(jsonb_build_object('k','again','t','للزبون طلبية أخرى قبل قليل (#'||prev.id||')'));
    end if;
  end if;
  -- 2) bot signs
  if coalesce(fr->>'bots','true') <> 'false' then
    if hp is not null then fl := fl || jsonb_build_array(jsonb_build_object('k','bot','t','بوت محتمل: ملأ خانة مخفية'));
    elsif ft is not null and ft < 3 then fl := fl || jsonb_build_array(jsonb_build_object('k','bot','t','بوت محتمل: مُلئت الاستمارة في '||round(ft)||' ثوانٍ'));
    end if;
  end if;
  -- 3) many phones from the same device / internet today
  if v_dev is not null or v_ip is not null then
    select count(distinct public.dz_phone(o.customer->>'phone')) into n from public.orders o
      where o.store_id = store and o.created_at > now() - interval '24 hours' and public.dz_phone(o.customer->>'phone') <> ph
        and ((v_dev is not null and o.dev = v_dev) or (v_ip is not null and o.ip = v_ip));
    if n >= 2 then fl := fl || jsonb_build_array(jsonb_build_object('k','device','t',(n+1)||' أرقام هاتف مختلفة من نفس الجهاز أو الإنترنت اليوم')); end if;
  end if;
  -- 4) blacklist and odd names
  select blacklist_reason into nm from public.customers c where c.store_id = store and c.phone = ph and c.blacklist;
  if found then fl := fl || jsonb_build_array(jsonb_build_object('k','black','t','زبون في القائمة السوداء'||coalesce(': '||nullif(nm,''),''))); end if;
  nm := trim(customer->>'name');
  if length(regexp_replace(nm, '[^[:alpha:]]', '', 'g')) < 3 or nm ~ '(.)\1\1\1' then fl := fl || jsonb_build_array(jsonb_build_object('k','name','t','اسم غير طبيعي: '||left(nm,40))); end if;
  insert into public.orders(store_id, source, customer, items, total, shipping, shipping_company, history, flags, ip, dev)
  values (store, case when retail then 'retail' else 'web' end, customer, fixed, tot, coalesce((sf->>'fee')::int,0), sf->>'company', jsonb_build_array(jsonb_build_object('at', now(), 'what', 'new')),
    case when jsonb_array_length(fl) > 0 then fl end, v_ip, v_dev)
  returning id into oid;
  return oid;
end $function$
;

CREATE OR REPLACE FUNCTION public.admin_create_staff(p_name text, p_phone text, p_role text, p_password text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions'
AS $function$
declare uid uuid := gen_random_uuid(); em text; d text := regexp_replace(coalesce(p_phone,''),'\D','','g'); st text := public.my_store();
begin
  if public.my_role() <> 'owner' then raise exception 'not allowed'; end if;
  if coalesce(trim(p_name),'') = '' then raise exception 'name required'; end if;
  if length(d) < 9 then raise exception 'bad phone'; end if;
  if p_role not in ('confirmer','preparer','driver','packer') then raise exception 'bad role'; end if;
  if length(coalesce(p_password,'')) < 8 then raise exception 'short password'; end if;
  em := public.staff_login_email(d);
  if exists (select 1 from auth.users where email = em) then raise exception 'phone exists'; end if;
  insert into auth.users (instance_id, id, aud, role, email, encrypted_password, email_confirmed_at, raw_app_meta_data, raw_user_meta_data, created_at, updated_at, confirmation_token, recovery_token, email_change_token_new, email_change)
  values ('00000000-0000-0000-0000-000000000000', uid, 'authenticated', 'authenticated', em, crypt(p_password, gen_salt('bf')), now(),
    '{"provider":"email","providers":["email"]}'::jsonb, jsonb_build_object('name', trim(p_name), 'phone', '0'||right(d,9), 'store_id', st), now(), now(), '', '', '', '');
  insert into auth.identities (user_id, provider_id, identity_data, provider, last_sign_in_at, created_at, updated_at)
  values (uid, uid::text, jsonb_build_object('sub', uid::text, 'email', em, 'email_verified', true), 'email', now(), now(), now());
  insert into public.profiles(id, name, phone, role, store_id) values (uid, trim(p_name), '0'||right(d,9), p_role, st)
    on conflict (id) do update set name = excluded.name, phone = excluded.phone, role = excluded.role, store_id = excluded.store_id;
  return uid;
end $function$
;

CREATE OR REPLACE FUNCTION public.admin_set_password(uid uuid, p_password text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions'
AS $function$
begin
  if public.my_role() <> 'owner' then raise exception 'not allowed'; end if;
  if length(coalesce(p_password,'')) < 8 then raise exception 'short password'; end if;
  if not exists (select 1 from public.profiles where id = uid and store_id = public.my_store() and role <> 'owner') then raise exception 'not allowed'; end if;
  update auth.users set encrypted_password = crypt(p_password, gen_salt('bf')), updated_at = now() where id = uid;
end $function$
;

-- 9) Indexes for growth.
create index if not exists orders_store_created_idx on public.orders (store_id, created_at desc);
create index if not exists orders_store_dzphone_idx on public.orders (store_id, public.dz_phone(customer->>'phone'));
create index if not exists orders_store_ip_recent_idx on public.orders (store_id, ip, created_at);
