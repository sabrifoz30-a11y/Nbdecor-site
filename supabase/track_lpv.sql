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
  where x->>'e' in ('visit','cat','search','view','add','cart','fill','send','order','fail','howto','help','leave','shop','dl','pick','wa','seen','abv','lpv');
end $function$
