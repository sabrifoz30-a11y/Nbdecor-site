-- قواعد الحماية من السبام (إعدادات المتجر ← الحماية)
-- settings.data.spam = {level, attackUntil, rules:[{k,on,v}], allow:[phones], trust:[device ids]}
create or replace function public.orders_spam_rules()
returns trigger language plpgsql security definer set search_path to 'public' as $$
declare sp jsonb; r jsonb; fl jsonb := '[]'::jsonb; ph text; v text; nm text; ad text; n int; chk text; allow text := null;
begin
  if coalesce(new.source,'') = 'manual' then return new; end if;
  select data->'spam' into sp from public.settings where store_id = new.store_id;
  chk := new.customer->>'_chk';
  new.customer := new.customer - '_chk';
  if sp is null or jsonb_typeof(sp) <> 'object' then return new; end if;
  ph := public.dz_phone(new.customer->>'phone');
  nm := lower(coalesce(new.customer->>'name',''));
  ad := lower(coalesce(new.customer->>'address',''));
  -- attack mode: every order must pass the quick check in the shop
  if (sp->>'attackUntil') ~ '^\d{4}-' and (sp->>'attackUntil')::timestamptz > now() and coalesce(chk,'') !~ '^ok-[0-9]{6,}$' then
    fl := fl || jsonb_build_array(jsonb_build_object('k','bot','t','وضع الهجوم: لم يمرّ بالتحقق'));
  end if;
  for r in select * from jsonb_array_elements(case when jsonb_typeof(sp->'rules') = 'array' then sp->'rules' else '[]'::jsonb end) loop
    if coalesce(r->>'on','true') = 'false' then continue; end if;
    if r->>'k' = 'words' and jsonb_typeof(r->'v') = 'array' then
      select x into v from jsonb_array_elements_text(r->'v') x where length(trim(x)) > 1 and (position(lower(trim(x)) in nm) > 0 or position(lower(trim(x)) in ad) > 0) limit 1;
      if found then fl := fl || jsonb_build_array(jsonb_build_object('k','rule','t','كلمة ممنوعة: '||v)); end if;
    elsif r->>'k' = 'phones' and jsonb_typeof(r->'v') = 'array' and ph is not null then
      if exists (select 1 from jsonb_array_elements_text(r->'v') x where public.dz_phone(x) = ph) then fl := fl || jsonb_build_array(jsonb_build_object('k','rule','t','رقم في قائمة «أرقام لا أريد طلباتها»')); end if;
    elsif r->>'k' = 'repeat' and ph is not null then
      select count(*) into n from public.orders o where o.store_id = new.store_id and public.dz_phone(o.customer->>'phone') = ph and o.created_at > now() - interval '7 days';
      if n + 1 >= greatest(coalesce(nullif(r->>'v','')::int, 3), 2) then fl := fl || jsonb_build_array(jsonb_build_object('k','rule','t','نفس الرقم طلب '||(n+1)||' مرات في 7 أيام')); end if;
    elsif r->>'k' = 'wil' and jsonb_typeof(r->'v') = 'array' then
      if exists (select 1 from jsonb_array_elements_text(r->'v') x where x = coalesce(new.customer->>'wilaya_no','')) then fl := fl || jsonb_build_array(jsonb_build_object('k','warn','t','ولاية تريد التحقق منها')); end if;
    elsif r->>'k' = 'qty' then
      select coalesce(sum(case when (i->>'qty') ~ '^[0-9]+$' then (i->>'qty')::int else 0 end),0) into n from jsonb_array_elements(coalesce(new.items,'[]'::jsonb)) i;
      if n >= greatest(coalesce(nullif(r->>'v','')::int, 5), 2) then fl := fl || jsonb_build_array(jsonb_build_object('k','warn','t','كمية كبيرة: '||n||' قطعة')); end if;
    elsif r->>'k' = 'ret' and ph is not null then
      if exists (select 1 from public.orders o where o.store_id = new.store_id and public.dz_phone(o.customer->>'phone') = ph and o.status = 'returned') then fl := fl || jsonb_build_array(jsonb_build_object('k','warn','t','هذا الزبون أرجع طلبية من قبل')); end if;
    elsif r->>'k' = 'regular' and ph is not null then
      if exists (select 1 from public.orders o where o.store_id = new.store_id and public.dz_phone(o.customer->>'phone') = ph and o.status = 'delivered') then allow := 'زبون دائم'; end if;
    end if;
  end loop;
  if ph is not null and jsonb_typeof(sp->'allow') = 'array' and exists (select 1 from jsonb_array_elements_text(sp->'allow') x where public.dz_phone(x) = ph) then allow := 'رقم موثوق'; end if;
  if new.dev is not null and jsonb_typeof(sp->'trust') = 'array' and exists (select 1 from jsonb_array_elements_text(sp->'trust') x where x = new.dev) then allow := 'جهاز الفريق'; end if;
  -- blocked device (after allow checks so it wins)
  if new.dev is not null and jsonb_typeof(sp->'blockDev') = 'array' and exists (select 1 from jsonb_array_elements_text(sp->'blockDev') x where x = new.dev) then fl := fl || jsonb_build_array(jsonb_build_object('k','black','t','جهاز محظور')); allow := null; end if;
  if jsonb_array_length(fl) > 0 then new.flags := coalesce(new.flags,'[]'::jsonb) || fl; end if;
  if allow is not null then new.rmeta := coalesce(new.rmeta,'{}'::jsonb) || jsonb_build_object('notspam', true, 'allow', allow); end if;
  return new;
exception when others then return new;
end $$;
drop trigger if exists orders_spam on public.orders;
create trigger orders_spam before insert on public.orders for each row execute function public.orders_spam_rules();

create or replace function public.order_held(o orders)
returns boolean language plpgsql stable security definer set search_path to 'public' as $$
declare lv text;
begin
  if o.flags is null or jsonb_typeof(o.flags) <> 'array' or jsonb_array_length(o.flags) = 0 then return false; end if;
  if coalesce(o.source,'') = 'manual' then return false; end if;
  if coalesce((o.rmeta->>'notspam')::boolean, false) then return false; end if;
  select coalesce(data->'spam'->>'level','std') into lv from public.settings where store_id = o.store_id;
  if lv = 'off' then return exists (select 1 from jsonb_array_elements(o.flags) x where x->>'k' in ('black','rule')); end if;
  if lv = 'strict' then return exists (select 1 from jsonb_array_elements(o.flags) x where x->>'k' <> 'dup'); end if;
  return exists (select 1 from jsonb_array_elements(o.flags) x where x->>'k' in ('bot','device','black','rule'));
end $$;
