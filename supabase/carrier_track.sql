-- Retail tracking sync with the carrier (Ecotrack platform + DHD).
-- carrier_track_start(): queues one GET /api/v1/get/orders?tracking=X per parcel (max 40, least recently synced first).
-- carrier_track_check(): reads the answers, maps the carrier status and updates orders.status / orders.rmeta.
create table if not exists public.carrier_track (rid bigint primary key, order_id bigint not null, store_id text not null, at timestamptz not null default now());
alter table public.carrier_track enable row level security;

create or replace function public.carrier_track_start() returns int language plpgsql security definer set search_path = public as $$
declare st text := public.my_store(); sh jsonb; o record; comp jsonb; tok text; base text; rid bigint; n int := 0;
begin
  if public.my_role() not in ('owner','confirmer','preparer') then raise exception 'not allowed'; end if;
  delete from public.carrier_track where store_id = st and at < now() - interval '10 minutes';
  if exists (select 1 from public.carrier_track where store_id = st) then return -1; end if;
  select data->'shipping' into sh from public.settings where store_id = st;
  for o in select id, carrier_name, carrier_tracking from public.orders
     where store_id = st and carrier_tracking is not null and coalesce(shipped_at, carrier_at, created_at) > now() - interval '90 days'
       and (status = 'shipped' or (status = 'delivered' and coalesce(rmeta->>'pay','wait') = 'wait') or (status = 'returned' and coalesce((rmeta->>'retok')::boolean, false) = false))
     order by (rmeta->>'csync') nulls first, id limit 40 loop
    comp := null;
    select c into comp from jsonb_array_elements(coalesce(sh->'companies','[]'::jsonb)) c
      where c->>'kind' is null and coalesce(c->>'platform','ecotrack') in ('ecotrack','dhd') and coalesce(nullif(c->>'nick',''), c->>'name') = o.carrier_name limit 1;
    if comp is null then
      select c into comp from jsonb_array_elements(coalesce(sh->'companies','[]'::jsonb)) c
        where c->>'kind' is null and c->>'id' = sh->>'def' and coalesce(c->>'platform','ecotrack') in ('ecotrack','dhd');
    end if;
    continue when comp is null;
    select value into tok from public.secrets where store_id = st and key = 'carrier:'||(comp->>'id');
    base := rtrim(coalesce(comp->>'base',''),'/');
    continue when tok is null or base !~ '^https://[a-z0-9.-]+$';
    select net.http_get(url := base||'/api/v1/get/orders?tracking='||o.carrier_tracking,
      headers := jsonb_build_object('Authorization','Bearer '||tok,'Accept','application/json'), timeout_milliseconds := 20000) into rid;
    insert into public.carrier_track(rid, order_id, store_id) values (rid, o.id, st);
    n := n + 1;
  end loop;
  return n;
end $$;

create or replace function public.carrier_track_map(s text) returns text language sql immutable as $$
  select case
    when x in ('prete_a_expedier','en_ramassage','en_preparation_stock') then 'wait'
    when x = 'vers_hub' then 'tooff'
    when x = 'en_hub' then 'inoff'
    when x = 'vers_wilaya' then 'transit'
    when x = 'en_preparation' or x like '%attente%' then 'wil'
    when x = 'en_livraison' then 'out'
    when x like 'suspendu%' or x like 'annule%' then 'hold'
    when x like 'livre%' or x like 'encaisse%' or x like 'paiement%' or x like 'paye%' then 'delivered'
    when x in ('retour_recu','retour_archive','retour_archivee') then 'returned_ok'
    when x like 'retour%' then 'returned'
    else null end
  from (select translate(lower(coalesce(s,'')),'éèêëàâçûùîïô','eeeeaacuuiio') x) t $$;

create or replace function public.carrier_track_check() returns jsonb language plpgsql security definer set search_path = public as $$
declare st text := public.my_store(); q record; r record; j jsonb; d jsonb; o public.orders; m jsonb; cs text; k text; nst text; rs jsonb; why text; ch int := 0; left_n int;
begin
  if public.my_role() not in ('owner','confirmer','preparer') then raise exception 'not allowed'; end if;
  for q in select * from public.carrier_track where store_id = st loop
    select status_code, content, timed_out into r from net._http_response where id = q.rid;
    if not found then
      if q.at < now() - interval '2 minutes' then delete from public.carrier_track where rid = q.rid; end if;
      continue;
    end if;
    delete from public.carrier_track where rid = q.rid;
    begin j := r.content::jsonb; exception when others then j := null; end;
    d := j->'data'->0;
    continue when r.status_code not between 200 and 299 or d is null;
    select * into o from public.orders where id = q.order_id and store_id = st for update;
    continue when not found or d->>'tracking' is distinct from o.carrier_tracking;
    m := coalesce(o.rmeta,'{}'::jsonb); cs := d->>'status'; k := public.carrier_track_map(cs); nst := o.status;
    rs := d->'status_reason';
    why := case when jsonb_typeof(rs) = 'array' and jsonb_array_length(rs) > 0 then
      nullif(trim(coalesce(nullif(rs->-1->>'commentaires',''), rs->-1->>'remarque','')),'') end;
    m := m || jsonb_strip_nulls(jsonb_build_object('csync', now(), 'cst', cs, 'cupd', d->>'last_updated_at', 'cwhy', why,
      'driver', nullif(d->>'driver_name',''), 'driver_ph', nullif(d->>'driver_phone','')));
    if k in ('wait','tooff','inoff','transit','wil','out','hold') then
      if o.status in ('shipped','confirmed','preparing','ready') then nst := 'shipped';
        if m->>'trk' is distinct from k then m := m || jsonb_build_object('trk', k, 'trk_at', now()); end if;
      end if;
    elsif k = 'delivered' then nst := 'delivered';
      if coalesce(m->>'pay','wait') = 'wait' then
        m := m || jsonb_build_object('pay', case when d->>'payment_id' is not null or cs ~* '^(paiement|pay)' then 'paid' else 'wait' end);
      end if;
      if o.status <> 'delivered' then m := m || jsonb_build_object('trk_at', now()); end if;
    elsif k in ('returned','returned_ok') then nst := 'returned';
      if k = 'returned_ok' and not coalesce((m->>'retok')::boolean,false) then m := m || jsonb_build_object('retok', true, 'retok_at', now(), 'retok_by', 'carrier'); end if;
      if o.status <> 'returned' then m := m || jsonb_build_object('trk_at', now()); end if;
    end if;
    if nst is distinct from o.status or m->>'trk' is distinct from o.rmeta->>'trk' or m->>'pay' is distinct from o.rmeta->>'pay' or m->>'retok' is distinct from o.rmeta->>'retok' then
      ch := ch + 1;
      update public.orders set status = nst, rmeta = m, updated_at = now(),
        history = coalesce(history,'[]'::jsonb) || jsonb_build_array(jsonb_build_object('at', now(), 'what', 'carrier:'||coalesce(cs,''), 'by', coalesce(o.carrier_name,'carrier')))
      where id = o.id;
    else
      update public.orders set rmeta = m where id = o.id;
    end if;
  end loop;
  select count(*) into left_n from public.carrier_track where store_id = st;
  return jsonb_build_object('pending', left_n, 'changed', ch);
end $$;

revoke all on function public.carrier_track_start() from public, anon;
revoke all on function public.carrier_track_check() from public, anon;
grant execute on function public.carrier_track_start() to authenticated;
grant execute on function public.carrier_track_check() to authenticated;
