-- Channel page (/c): shows the products of the suppliers chosen in settings.chan.sups (even if hidden in the shop).
-- With no supplier chosen it shows the shop's visible products. Only product data is returned (no costs).
-- Extra channels: settings.chans = [{k, n, sups}] ; /c?k=<k> shows only that channel's suppliers.
drop function if exists public.channel_products(text);
create or replace function public.channel_products(store text, ch text default null) returns jsonb language plpgsql stable security definer set search_path = public as $$
declare sups int[]; src jsonb; r jsonb;
begin
  if ch is not null and ch <> '' then
    select x->'sups' into src from public.settings s, jsonb_array_elements(case when jsonb_typeof(s.data->'chans')='array' then s.data->'chans' else '[]'::jsonb end) x
      where s.store_id = store and x->>'k' = ch limit 1;
    if src is null then return '[]'::jsonb; end if;
  else
    select data->'chan'->'sups' into src from public.settings where store_id = store;
  end if;
  select array(select (x #>> '{}')::int from jsonb_array_elements(case when jsonb_typeof(src)='array' then src else '[]'::jsonb end) x where (x #>> '{}') ~ '^[0-9]{1,9}$') into sups;
  if cardinality(sups) = 0 then
    if ch is not null and ch <> '' then return '[]'::jsonb; end if;
    select coalesce(jsonb_agg(p.data order by p.ref), '[]') into r from public.products p where p.store_id = store and coalesce(p.data->>'hidden','false') <> 'true';
  else
    select coalesce(jsonb_agg(p.data order by p.ref), '[]') into r from public.products p
      where p.store_id = store and coalesce(p.data->>'chanHide','false') <> 'true'
        and exists (select 1 from public.product_costs c where c.product_id = p.id and c.store_id = store and c.supplier_id = any(sups)
                    and (c.is_main or not exists (select 1 from public.product_costs c2 where c2.product_id = p.id and c2.store_id = store and c2.is_main)));
  end if;
  return r;
end $$;
revoke all on function public.channel_products(text, text) from public;
grant execute on function public.channel_products(text, text) to anon, authenticated;
