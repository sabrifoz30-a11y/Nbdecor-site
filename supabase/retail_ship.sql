-- Retail: send one confirmed order to a carrier (Ecotrack platform + DHD for now).
-- Result is read with carrier_ship_check(oid) (same carrier_parcels format).
CREATE OR REPLACE FUNCTION public.retail_ship(oid bigint, cid text DEFAULT NULL)
 RETURNS bigint
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare st text := public.my_store(); o public.orders; sh jsonb; comp jsonb; tok text; base text; cu jsonb; ph text; w int; body jsonb; rid bigint;
  prod text; amt numeric; note text;
begin
  if public.my_role() not in ('owner','confirmer') then raise exception 'not allowed'; end if;
  select * into o from public.orders where id = oid and store_id = st for update;
  if not found then raise exception 'no order'; end if;
  if o.status not in ('confirmed','preparing','ready') then raise exception 'not confirmed'; end if;
  if o.carrier_tracking is not null then raise exception 'already shipped'; end if;
  if o.carrier_parcels is not null and exists (select 1 from jsonb_array_elements(o.carrier_parcels) x where x ? 'rid') then raise exception 'pending'; end if;
  select data->'shipping' into sh from public.settings where store_id = st;
  select c into comp from jsonb_array_elements(coalesce(sh->'companies','[]'::jsonb)) c where c->>'id' = coalesce(cid, sh->>'def') and c->>'kind' is null;
  if comp is null then raise exception 'no company'; end if;
  if coalesce(comp->>'platform','ecotrack') not in ('ecotrack','dhd') then raise exception 'platform not supported yet'; end if;
  select value into tok from public.secrets where store_id = st and key = 'carrier:'||(comp->>'id');
  if tok is null then raise exception 'no token'; end if;
  base := rtrim(coalesce(comp->>'base',''),'/');
  if base !~ '^https://[a-z0-9.-]+$' then raise exception 'bad base url'; end if;
  cu := o.customer;
  ph := public.dz_phone(cu->>'phone'); if ph is null then raise exception 'bad phone'; end if;
  w := coalesce(nullif(cu->>'wilaya_no','')::int, nullif(split_part(coalesce(cu->>'wilaya',''),' ',1),'')::int);
  if w is null then raise exception 'no wilaya'; end if;
  if coalesce(cu->>'commune','') = '' then raise exception 'no commune'; end if;
  prod := (select string_agg(coalesce(nullif(x->>'name',''), x->>'ref','')||case when jsonb_typeof(x->'variant')='array' and jsonb_array_length(x->'variant')>0 then ' ('||(select string_agg(v,'/') from jsonb_array_elements_text(x->'variant') v)||')' else '' end||' x'||coalesce(x->>'qty','1'), ', ') from jsonb_array_elements(o.items) x);
  amt := coalesce(o.total,0) + coalesce(o.shipping,0);
  note := concat_ws(' · ',
    case when (comp->>'open')::boolean is true then 'Ouverture du colis : autorisée' end,
    nullif(trim(coalesce(cu->>'notes','')),''));
  body := jsonb_strip_nulls(jsonb_build_object(
    'reference', '#'||o.id,
    'nom_client', left(coalesce(cu->>'name',''),255), 'telephone', ph,
    'adresse', left(coalesce(nullif(trim(cu->>'address'),''), cu->>'commune'),255), 'commune', cu->>'commune', 'code_wilaya', w,
    'montant', amt,
    'remarque', left(nullif(note,''),255),
    'produit', left(coalesce(prod,''),255),
    'type', 1, 'stop_desk', case when cu->>'delivery' = 'مكتب' then 1 else 0 end, 'stock', 0));
  select net.http_post(url := base||'/api/v1/create/order', body := body,
    headers := jsonb_build_object('Authorization','Bearer '||tok,'Content-Type','application/json','Accept','application/json'), timeout_milliseconds := 30000) into rid;
  insert into public.carrier_requests(rid, store_id) values (rid, st);
  update public.orders set carrier_parcels = jsonb_build_array(jsonb_build_object('i',1,'rid',rid)), carrier_req = rid, carrier_name = coalesce(nullif(comp->>'nick',''), comp->>'name') where id = oid;
  return rid;
end $function$;
GRANT EXECUTE ON FUNCTION public.retail_ship(bigint, text) TO authenticated;
