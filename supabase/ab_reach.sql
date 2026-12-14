create or replace function public.ab_reach(pref text)
returns jsonb language plpgsql stable security definer set search_path to 'public' as $$
declare st text := public.my_store(); n bigint;
begin
  if public.my_role() <> 'owner' then raise exception 'not allowed'; end if;
  select count(distinct (e.vid, date_trunc('day', e.at))) into n from public.shop_events e
   where e.store_id = st and e.ev = 'view' and e.data->>'ref' = pref and e.at >= now() - interval '14 days';
  return jsonb_build_object('n', coalesce(n,0), 'days', 14);
end $$;
grant execute on function public.ab_reach(text) to authenticated;
