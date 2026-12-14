-- A/B tests (retail): place_order honours the price of the visitor's running test variant; ab_stats() gives the results.
CREATE OR REPLACE FUNCTION public.place_order(customer jsonb, items jsonb, store text DEFAULT 'nbdecor'::text)
 RETURNS bigint
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare oid bigint; tot numeric := 0; fr jsonb; fl jsonb := '[]'::jsonb; v_ip text; v_dev text; ph text; hp text; ft numeric; prev public.orders; dh int; n int; nm text; it jsonb; sf jsonb; pcs int := 0; mq int; p jsonb; pr numeric; q int; fixed jsonb := '[]'::jsonb; ct int; sh jsonb; comp jsonb; retail boolean := false; vk text; ve jsonb; abv jsonb;
begin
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

create index if not exists shop_events_store_ev_at on public.shop_events(store_id, ev, at);

create or replace function public.ab_stats(tid text, since timestamptz) returns jsonb language plpgsql stable security definer set search_path = public as $$
declare st text := public.my_store(); r jsonb;
begin
  if public.my_role() <> 'owner' then raise exception 'not allowed'; end if;
  with v as (
    select e.data->>'v' k, count(distinct e.vid) n from public.shop_events e
     where e.store_id = st and e.ev = 'abv' and e.data->>'t' = tid and e.at >= since group by 1),
  o as (
    select x->'ab'->>'v' k, count(distinct o.id) n,
      count(distinct o.id) filter (where o.status not in ('cancelled')) ok,
      count(distinct o.id) filter (where o.status = 'delivered') del,
      coalesce(sum((x->>'price')::numeric * (x->>'qty')::numeric) filter (where o.status not in ('cancelled','returned')),0) rev,
      coalesce(sum((x->>'qty')::numeric) filter (where o.status not in ('cancelled','returned')),0) qty
    from public.orders o, jsonb_array_elements(o.items) x
     where o.store_id = st and o.created_at >= since and jsonb_typeof(o.items) = 'array' and x->'ab'->>'t' = tid
       and not public.order_held(o) group by 1)
  select jsonb_build_object('views', coalesce((select jsonb_object_agg(k, n) from v where k is not null), '{}'::jsonb),
    'orders', coalesce((select jsonb_object_agg(k, jsonb_build_object('n', n, 'ok', ok, 'del', del, 'rev', rev, 'qty', qty)) from o where k is not null), '{}'::jsonb)) into r;
  return r;
end $$;
revoke all on function public.ab_stats(text, timestamptz) from public, anon;
grant execute on function public.ab_stats(text, timestamptz) to authenticated;

-- allow the A/B view event
CREATE OR REPLACE FUNCTION public.track(store text, vid text, sid text, evs jsonb)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
begin
  if store !~ '^[a-z0-9-]{1,40}$' or vid !~ '^[a-z0-9]{8,40}$' or sid !~ '^[a-z0-9]{8,40}$' then return; end if;
  if jsonb_typeof(evs) <> 'array' or jsonb_array_length(evs) = 0 or jsonb_array_length(evs) > 40 or length(evs::text) > 20000 then return; end if;
  if not exists (select 1 from public.stores where id = store) then return; end if;
  -- simple flood guard: at most 600 events per visit
  if (select count(*) from public.shop_events e where e.store_id = store and e.sid = track.sid) > 600 then return; end if;
  insert into public.shop_events(store_id, vid, sid, ev, data, at)
  select store, vid, sid, x->>'e', case when jsonb_typeof(x->'d') = 'object' then x->'d' end,
         case when (x->>'t') ~ '^[0-9]{12,14}$' and abs((x->>'t')::bigint/1000 - extract(epoch from now())) < 600 then to_timestamp((x->>'t')::bigint/1000.0) else now() end
  from jsonb_array_elements(evs) x
  where x->>'e' in ('visit','cat','search','view','add','cart','fill','send','order','fail','howto','help','leave','shop','dl','pick','wa','seen','abv');
end $function$
;
