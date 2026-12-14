-- MDM Express support (x-api-key, api.mdm.express) + Ecom Delivery fix (Token/Key headers, /Api_v1/Test)
CREATE OR REPLACE FUNCTION public.carrier_call(cid text, path text, q jsonb DEFAULT '{}'::jsonb)
 RETURNS bigint
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare tok text; aid text; base text; comp jsonb; rid bigint; st text := public.my_store();
begin
  if public.my_role() not in ('owner','confirmer') then raise exception 'not allowed'; end if;
  select value into tok from public.secrets where store_id = st and key = 'carrier:'||cid;
  if tok is null then raise exception 'no token'; end if;
  select c into comp from public.settings s, jsonb_array_elements(coalesce(s.data->'shipping'->'companies','[]'::jsonb)) c where s.store_id = st and c->>'id' = cid;
  base := rtrim(coalesce(comp->>'base',''),'/');
  if comp->>'platform' = 'maystro' then base := 'https://backend.maystro-delivery.com'; end if;
  if comp->>'platform' = 'zrnew' then base := 'https://api.zrexpress.app'; end if;
  if comp->>'platform' = 'elogistia' then base := 'https://api.elogistia.com'; end if;
  if comp->>'platform' = 'ecomdz' then base := 'https://ecom-dz.net'; end if;
  if comp->>'platform' = 'zimou' then base := 'https://zimou.express'; end if;
  if comp->>'platform' = 'mdm' then base := 'https://api.mdm.express'; end if;
  if base !~ '^https://[a-z0-9.-]+$' then raise exception 'bad base url'; end if;
  select value into aid from public.secrets where store_id = st and key = 'carrier:'||cid||'-apiid';
  if comp->>'platform' = 'yalidine' then
    if path not in ('/v1/wilayas/','/v1/communes/','/v1/centers/','/v1/fees/','/v1/deliveryfees/','/v1/histories/') then raise exception 'path not allowed'; end if;
    if aid is null then raise exception 'no api id'; end if;
    select net.http_get(url := base||path, params := q, headers := jsonb_build_object('X-API-ID', aid, 'X-API-TOKEN', tok, 'Accept','application/json'), timeout_milliseconds := 20000) into rid;
  elsif comp->>'platform' = 'maystro' then
    -- Maystro Delivery: Django REST token auth (Authorization: Token <key>)
    if path not in ('/api/stores/orders/','/api/base/wilayas/','/api/base/communes/') then raise exception 'path not allowed'; end if;
    select net.http_get(url := base||path, params := jsonb_build_object('country','1') || q, headers := jsonb_build_object('Authorization','Token '||tok,'Accept','application/json'), timeout_milliseconds := 20000) into rid;
  elsif comp->>'platform' = 'zrnew' then
    -- ZR Express (new platform): X-Tenant + X-Api-Key headers
    if path not in ('/api/v1/delivery-pricing/rates') then raise exception 'path not allowed'; end if;
    if aid is null then raise exception 'no api id'; end if;
    select net.http_get(url := base||path, params := q, headers := jsonb_build_object('X-Tenant', aid, 'X-Api-Key', tok, 'Accept','application/json'), timeout_milliseconds := 20000) into rid;
  elsif comp->>'platform' = 'elogistia' then
    -- Elogistia: Authorization: Bearer <api key>
    if path not in ('/v1/orders') then raise exception 'path not allowed'; end if;
    select net.http_get(url := base||path, params := jsonb_build_object('per_page','1') || q, headers := jsonb_build_object('Authorization','Bearer '||tok,'Accept','application/json'), timeout_milliseconds := 20000) into rid;
  elsif comp->>'platform' = 'ecomdz' then
    -- Ecom Delivery: headers Token + Key (per KaziSTM/vargo EcomDeliveryDriver)
    if path not in ('/Api_v1/Test') then raise exception 'path not allowed'; end if;
    if aid is null then raise exception 'no api id'; end if;
    select net.http_get(url := base||path, params := q, headers := jsonb_build_object('Token', tok, 'Key', aid, 'Accept','application/json'), timeout_milliseconds := 20000) into rid;
  elsif comp->>'platform' = 'mdm' then
    -- MDM Express: x-api-key header (per KaziSTM/vargo MdmDriver)
    if path not in ('/api/auth/me') then raise exception 'path not allowed'; end if;
    select net.http_get(url := base||path, params := q, headers := jsonb_build_object('x-api-key', tok, 'Accept','application/json'), timeout_milliseconds := 20000) into rid;
  elsif comp->>'platform' = 'zimou' then
    -- Zimou Express: Authorization: Bearer <token>
    if path not in ('/api/v3/user') then raise exception 'path not allowed'; end if;
    select net.http_get(url := base||path, params := q, headers := jsonb_build_object('Authorization','Bearer '||tok,'Accept','application/json'), timeout_milliseconds := 20000) into rid;
  elsif comp->>'platform' = 'noest' then
    if path not in ('/api/public/desks','/api/public/fees','/api/public/get/wilayas','/api/public/get/communes') then raise exception 'path not allowed'; end if;
    if aid is null then raise exception 'no api id'; end if;
    if length(aid) > length(tok) then declare t text := tok; begin tok := aid; aid := t; end; end if;
    select net.http_get(url := base||path, params := q || jsonb_build_object('api_token', tok, 'user_guid', aid), headers := jsonb_build_object('Authorization','Bearer '||tok,'Accept','application/json'), timeout_milliseconds := 20000) into rid;
  else
    if path not in ('/api/v1/get/wilayas','/api/v1/get/fees','/api/v1/get/communes','/api/v1/get/tracking/info') then raise exception 'path not allowed'; end if;
    select net.http_get(url := base||path, params := q || jsonb_build_object('api_token', tok), headers := jsonb_build_object('Authorization','Bearer '||tok,'Accept','application/json'), timeout_milliseconds := 20000) into rid;
  end if;
  insert into public.carrier_requests(rid, store_id) values (rid, st);
  return rid;
end $function$;
