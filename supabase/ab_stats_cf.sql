CREATE OR REPLACE FUNCTION public.ab_stats(tid text, since timestamp with time zone)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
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
      count(distinct o.id) filter (where o.status = 'returned') ret,
      count(distinct o.id) filter (where o.status <> 'cancelled' and (x->>'qty')::numeric >= 2) multi,
      coalesce(sum((x->>'price')::numeric * (x->>'qty')::numeric) filter (where o.status = 'delivered'),0) drev,
      coalesce(sum((x->>'qty')::numeric) filter (where o.status = 'delivered'),0) dqty,
      count(distinct o.id) filter (where o.status in ('confirmed','preparing','ready','shipped','delivered','returned')) cf,
      coalesce(sum((x->>'price')::numeric * (x->>'qty')::numeric) filter (where o.status not in ('cancelled','returned')),0) rev,
      coalesce(sum((x->>'qty')::numeric) filter (where o.status not in ('cancelled','returned')),0) qty
    from public.orders o, jsonb_array_elements(o.items) x
     where o.store_id = st and o.created_at >= since and jsonb_typeof(o.items) = 'array' and x->'ab'->>'t' = tid
       and not public.order_held(o) group by 1),
  c as (
    select x->'ab'->>'v' k, concat_ws(' / ', nullif(x->>'color',''), nullif(x->'x'->>'0',''), nullif(x->'x'->>'1',''), nullif(x->'x'->>'2','')) vk,
      count(distinct o.id) filter (where o.status <> 'cancelled') n,
      coalesce(sum((x->>'qty')::numeric) filter (where o.status not in ('cancelled','returned')),0) qty,
      coalesce(sum((x->>'price')::numeric * (x->>'qty')::numeric) filter (where o.status = 'delivered'),0) drev
    from public.orders o, jsonb_array_elements(o.items) x
     where o.store_id = st and o.created_at >= since and jsonb_typeof(o.items) = 'array' and x->'ab'->>'t' = tid
       and not public.order_held(o) group by 1, 2)
  select jsonb_build_object('views', coalesce((select jsonb_object_agg(k, n) from v where k is not null), '{}'::jsonb),
    'orders', coalesce((select jsonb_object_agg(k, jsonb_build_object('n', n, 'ok', ok, 'del', del, 'cf', cf, 'ret', ret, 'multi', multi, 'drev', drev, 'dqty', dqty, 'rev', rev, 'qty', qty)) from o where k is not null), '{}'::jsonb),
    'vars', coalesce((select jsonb_object_agg(k, m) from (select k, jsonb_object_agg(vk, jsonb_build_object('n', n, 'qty', qty, 'drev', drev)) m from c where k is not null group by k) z), '{}'::jsonb)) into r;
  return r;
end $function$
