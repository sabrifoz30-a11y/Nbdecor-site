-- Marketing analytics: visits, orders, confirmed and delivered per traffic source / campaign (owner only)
create or replace function public.an_mkt(since timestamptz, till timestamptz, pref text default null) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare st text := public.my_store(); r jsonb;
begin
  if public.my_role() <> 'owner' then raise exception 'not allowed'; end if;
  with e as (select vid, ev, data, at from public.shop_events where store_id = st and at >= since and at <= till),
  vs as (select vid, (array_agg(coalesce(nullif(data->>'src',''),'مباشر') order by at))[1] src,
                (array_agg(nullif(data->>'cmp','') order by at) filter (where data ? 'cmp'))[1] cmp,
                (array_agg(nullif(data->>'ad','') order by at) filter (where data ? 'ad'))[1] ad
         from e where ev = 'visit' group by vid),
  pv as (select distinct vid from e where pref is null or (ev = 'view' and data->>'ref' = pref)),
  od as (select distinct e.vid, (e.data->>'no') no from e where e.ev = 'order' and (e.data->>'no') ~ '^[0-9]+$'),
  oo as (select od.vid, o.id, o.status, o.total from od join public.orders o on o.id = od.no::bigint and o.store_id = st
         where pref is null or exists (select 1 from jsonb_array_elements(case when jsonb_typeof(o.items) = 'array' then o.items else '[]'::jsonb end) it where it->>'ref' = pref))
  select jsonb_build_object(
    'visits', (select count(*) from pv),
    'sources', coalesce((select jsonb_agg(x order by x->>'v' desc) from (
        select jsonb_build_object('s', coalesce(vs.src,'مباشر'), 'v', count(distinct pv.vid),
          'o', count(distinct oo.id), 'c', count(distinct oo.id) filter (where oo.status in ('confirmed','preparing','ready','missing','shipped','delivered','returned')),
          'd', count(distinct oo.id) filter (where oo.status = 'delivered')) x
        from pv left join vs on vs.vid = pv.vid left join oo on oo.vid = pv.vid group by coalesce(vs.src,'مباشر')) y), '[]'::jsonb),
    'campaigns', coalesce((select jsonb_agg(x) from (
        select jsonb_build_object('s', vs.cmp, 'v', count(distinct pv.vid), 'o', count(distinct oo.id), 'c', count(distinct oo.id) filter (where oo.status in ('confirmed','preparing','ready','missing','shipped','delivered','returned')), 'd', count(distinct oo.id) filter (where oo.status = 'delivered'), 'r', coalesce((select sum(t) from (select distinct oo2.id, oo2.total t from oo oo2 join vs vs2 on vs2.vid = oo2.vid where vs2.cmp = vs.cmp and oo2.status = 'delivered') q),0)) x
        from pv join vs on vs.vid = pv.vid and vs.cmp is not null left join oo on oo.vid = pv.vid group by vs.cmp order by count(distinct pv.vid) desc limit 20) y), '[]'::jsonb),
    'ads', coalesce((select jsonb_agg(x) from (
        select jsonb_build_object('s', vs.cmp, 'a', vs.ad, 'v', count(distinct pv.vid), 'o', count(distinct oo.id), 'c', count(distinct oo.id) filter (where oo.status in ('confirmed','preparing','ready','missing','shipped','delivered','returned')), 'd', count(distinct oo.id) filter (where oo.status = 'delivered'), 'r', coalesce((select sum(t) from (select distinct oo2.id, oo2.total t from oo oo2 join vs vs2 on vs2.vid = oo2.vid where vs2.cmp is not distinct from vs.cmp and vs2.ad = vs.ad and oo2.status = 'delivered') q),0)) x
        from pv join vs on vs.vid = pv.vid and vs.ad is not null left join oo on oo.vid = pv.vid group by vs.cmp, vs.ad order by count(distinct pv.vid) desc limit 50) y), '[]'::jsonb)
  ) into r;
  return r;
end $$;
revoke all on function public.an_mkt(timestamptz, timestamptz, text) from public, anon;
grant execute on function public.an_mkt(timestamptz, timestamptz, text) to authenticated;
