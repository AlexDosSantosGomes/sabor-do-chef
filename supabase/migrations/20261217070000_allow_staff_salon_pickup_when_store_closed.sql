-- Libera a exceção de loja fechada exclusivamente para retirada iniciada por funcionário validado na Edge Function.
-- As duas RPCs permanecem executáveis somente por service_role.
begin;

drop function if exists public.create_customer_order(text,text,text,text,text,boolean,integer,jsonb,text);
drop function if exists public.create_delivery_order(text,text,text,text,boolean,integer,jsonb,text);

CREATE OR REPLACE FUNCTION public.create_delivery_order(p_customer_name text, p_customer_phone text, p_delivery_address text, p_payment_method text, p_needs_change boolean, p_change_for_cents integer, p_items jsonb, p_customer_notes text DEFAULT NULL::text, p_allow_when_closed boolean DEFAULT false)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
 v_item jsonb; v_product_id uuid; v_quantity integer; v_product_name text;
 v_price_cents integer; v_stock integer; v_active boolean; v_total integer := 0;
 v_order_id uuid; v_order_number bigint; v_order_item_id uuid; v_phone_digits text;
 v_count integer; v_distinct_count integer; v_sides_by_unit jsonb; v_unit_sides jsonb;
 v_side_count integer; v_side_text text; v_side text; v_unit_index integer; v_notes text;
 v_legacy_sides jsonb; v_notes_by_unit jsonb; v_unit_note text; v_unit_text text;
begin
 if not coalesce(p_allow_when_closed,false) and not coalesce((select is_open from public.store_settings where id = true), true) then raise exception 'A loja está fechada no momento. Não estamos recebendo novos pedidos.'; end if;
 if length(trim(coalesce(p_customer_name,''))) < 2 or length(p_customer_name)>100 then raise exception 'Informe um nome válido.'; end if;
 v_phone_digits := regexp_replace(coalesce(p_customer_phone,''),'[^0-9]','','g');
 if length(v_phone_digits)<10 or length(v_phone_digits)>13 then raise exception 'Informe um telefone válido com DDD.'; end if;
 if length(trim(coalesce(p_delivery_address,'')))<8 or length(p_delivery_address)>300 then raise exception 'Informe um endereço completo.'; end if;
 if length(trim(coalesce(p_customer_notes,''))) > 300 then raise exception 'A observação deve ter no máximo 300 caracteres.'; end if;
 if coalesce(p_payment_method,'') not in ('CASH','PIX','CARD') then raise exception 'Forma de pagamento inválida.'; end if;
 if coalesce(p_needs_change,false)=false then
   if p_change_for_cents is not null then raise exception 'Valor de troco inesperado.'; end if;
 elsif p_payment_method<>'CASH' or p_change_for_cents is null or p_change_for_cents<=0 then raise exception 'Dados de troco inválidos.'; end if;
 if coalesce(jsonb_typeof(p_items),'')<>'array' then raise exception 'Carrinho inválido.'; end if;
 v_count:=jsonb_array_length(p_items);
 if v_count<1 or v_count>30 then raise exception 'O pedido deve ter entre 1 e 30 produtos.'; end if;
 select count(distinct (x->>'product_id')::uuid) into v_distinct_count from jsonb_array_elements(p_items) x;
 if v_distinct_count<>v_count then raise exception 'Há produtos repetidos no carrinho.'; end if;
 for v_item in select value from jsonb_array_elements(p_items) order by (value->>'product_id')::uuid loop
   v_product_id:=(v_item->>'product_id')::uuid;
   if coalesce(v_item->>'quantity','') !~ '^[0-9]+$' then raise exception 'Quantidade inválida.'; end if;
   v_quantity:=(v_item->>'quantity')::integer;
   if v_quantity<1 or v_quantity>20 then raise exception 'Cada produto deve ter quantidade entre 1 e 20.'; end if;
   select name,price_cents,stock_quantity,active into v_product_name,v_price_cents,v_stock,v_active from public.products where id=v_product_id for update;
   if not found or v_active is not true then raise exception 'Um dos produtos não está mais disponível.'; end if;
   if v_stock<v_quantity then raise exception 'Estoque insuficiente para: %.',v_product_name; end if;

   if v_item ? 'accompaniments_by_unit' then
     v_sides_by_unit:=v_item->'accompaniments_by_unit';
   else
     v_legacy_sides:=coalesce(v_item->'accompaniments','[]'::jsonb);
     v_sides_by_unit:='[]'::jsonb;
     for v_unit_index in 1..v_quantity loop
       v_sides_by_unit:=v_sides_by_unit||jsonb_build_array(v_legacy_sides);
     end loop;
   end if;

   if coalesce(jsonb_typeof(v_sides_by_unit),'')<>'array' then raise exception 'As escolhas de acompanhamento estão inválidas para %.',v_product_name; end if;
   if jsonb_array_length(v_sides_by_unit)<>v_quantity then raise exception 'As escolhas de acompanhamento não correspondem à quantidade de pratos de %.',v_product_name; end if;
   for v_unit_index in 1..v_quantity loop
     v_unit_sides:=v_sides_by_unit->(v_unit_index-1);
     if coalesce(jsonb_typeof(v_unit_sides),'')<>'array' then raise exception 'As escolhas do prato % estão inválidas.',v_unit_index; end if;
     if jsonb_array_length(v_unit_sides)>2 then raise exception 'Escolha no máximo 2 acompanhamentos por prato.'; end if;
     v_side_count:=jsonb_array_length(v_unit_sides);
     if exists(select 1 from jsonb_array_elements(v_unit_sides) s where jsonb_typeof(s)<>'string') then raise exception 'Acompanhamento inválido.'; end if;
     if (select count(distinct value) from jsonb_array_elements_text(v_unit_sides))<>v_side_count then raise exception 'Acompanhamento repetido.'; end if;
     for v_side in select value from jsonb_array_elements_text(v_unit_sides) loop
       if not exists(select 1 from public.product_accompaniments pa where pa.product_id=v_product_id and pa.active=true and pa.name=v_side) then
         raise exception 'Acompanhamento não disponível para %: %.',v_product_name,v_side;
       end if;
     end loop;
   end loop;
   v_total:=v_total+(v_price_cents*v_quantity);
   if v_total>10000000 then raise exception 'Valor total do pedido excede o limite.'; end if;
 end loop;
 if coalesce(p_needs_change,false) and p_change_for_cents<=v_total then raise exception 'O valor informado para troco deve ser maior que o total do pedido.'; end if;
 insert into public.orders(order_type,status,table_id,customer_name,customer_phone,delivery_address,payment_method,total_cents,needs_change,change_for_cents,customer_notes)
 values('DELIVERY','RECEBIDO',null,trim(p_customer_name),v_phone_digits,trim(p_delivery_address),p_payment_method,v_total,coalesce(p_needs_change,false),case when p_needs_change then p_change_for_cents else null end,nullif(trim(coalesce(p_customer_notes,'')),''))
 returning id,order_number into v_order_id,v_order_number;
 for v_item in select value from jsonb_array_elements(p_items) loop
   v_product_id:=(v_item->>'product_id')::uuid; v_quantity:=(v_item->>'quantity')::integer;
   if v_item ? 'accompaniments_by_unit' then
     v_sides_by_unit:=v_item->'accompaniments_by_unit';
   else
     v_legacy_sides:=coalesce(v_item->'accompaniments','[]'::jsonb);
     v_sides_by_unit:='[]'::jsonb;
     for v_unit_index in 1..v_quantity loop
       v_sides_by_unit:=v_sides_by_unit||jsonb_build_array(v_legacy_sides);
     end loop;
   end if;
   select name,price_cents into v_product_name,v_price_cents from public.products where id=v_product_id;
   v_notes:=null;
   v_notes_by_unit:=case when v_item ? 'notes_by_unit' then v_item->'notes_by_unit' else '[]'::jsonb end;
   if coalesce(jsonb_typeof(v_notes_by_unit),'')<>'array' then
     raise exception 'As observações dos pratos estão em formato inválido.';
   end if;
   if jsonb_array_length(v_notes_by_unit) not in (0,v_quantity) then
     raise exception 'As observações não correspondem à quantidade de pratos de %.',v_product_name;
   end if;
   for v_unit_index in 1..v_quantity loop
     v_unit_sides:=v_sides_by_unit->(v_unit_index-1);
     select string_agg(value, ', ' order by ord) into v_side_text from jsonb_array_elements_text(v_unit_sides) with ordinality as x(value,ord);
     v_unit_note:=null;
     if jsonb_array_length(v_notes_by_unit)>0 then
       if coalesce(jsonb_typeof(v_notes_by_unit->(v_unit_index-1)),'')<>'string' then raise exception 'Observação inválida para o prato %.',v_unit_index; end if;
       v_unit_note:=nullif(trim(v_notes_by_unit->>(v_unit_index-1)),'');
     end if;
     if length(coalesce(v_unit_note,''))>200 then raise exception 'A observação de cada prato deve ter até 200 caracteres.'; end if;
     v_unit_text:=v_unit_note;
     if v_unit_text is not null then v_notes:=concat_ws(' | ',v_notes,'Prato '||v_unit_index||': '||v_unit_text); end if;
   end loop;
   insert into public.order_items(order_id,product_id,product_name_snapshot,unit_price_cents,quantity,notes)
   values(v_order_id,v_product_id,v_product_name,v_price_cents,v_quantity,v_notes) returning id into v_order_item_id;
   for v_unit_index in 1..v_quantity loop
     v_unit_sides:=v_sides_by_unit->(v_unit_index-1);
     for v_side in select value from jsonb_array_elements_text(v_unit_sides) loop
       insert into public.order_item_accompaniments(order_item_id,accompaniment_name,unit_index)
       values(v_order_item_id,v_side,v_unit_index);
     end loop;
   end loop;
   update public.products set stock_quantity=stock_quantity-v_quantity,updated_at=now() where id=v_product_id;
 end loop;
 return jsonb_build_object('order_id',v_order_id,'order_number',v_order_number,'total_cents',v_total);
end;
$function$;


CREATE OR REPLACE FUNCTION public.create_customer_order(p_order_type text, p_customer_name text, p_customer_phone text, p_delivery_address text, p_payment_method text, p_needs_change boolean, p_change_for_cents integer, p_items jsonb, p_customer_notes text DEFAULT NULL::text, p_staff_salon_pickup boolean DEFAULT false)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_result jsonb;
  v_order_id uuid;
  v_phone_digits text;
  v_phone_missing boolean := false;
  v_phone_for_validation text;
begin
  if p_order_type not in ('DELIVERY', 'PICKUP') then
    raise exception 'Modalidade de recebimento inválida.';
  end if;

  if p_order_type = 'DELIVERY' then
    if length(trim(coalesce(p_delivery_address, ''))) < 8 or length(p_delivery_address) > 300 then
      raise exception 'Informe um endereço completo.';
    end if;
    return public.create_delivery_order(
      p_customer_name, p_customer_phone, p_delivery_address, p_payment_method,
      p_needs_change, p_change_for_cents, p_items, p_customer_notes
    );
  end if;

  if length(trim(coalesce(p_delivery_address, ''))) > 0 then
    raise exception 'Retirada não deve conter endereço de entrega.';
  end if;

  v_phone_digits := regexp_replace(coalesce(p_customer_phone, ''), '[^0-9]', '', 'g');
  if length(v_phone_digits) = 0 then
    v_phone_missing := true;
    -- Valor temporário apenas para reutilizar a validação existente de estoque/pedido.
    v_phone_for_validation := '11999999999';
  elsif length(v_phone_digits) between 10 and 13 then
    v_phone_for_validation := v_phone_digits;
  else
    raise exception 'Informe um telefone válido com DDD ou deixe o campo vazio.';
  end if;

  v_result := public.create_delivery_order(
    p_customer_name, v_phone_for_validation, 'RETIRADA NO LOCAL', p_payment_method,
    p_needs_change, p_change_for_cents, p_items, p_customer_notes,
    coalesce(p_staff_salon_pickup,false)
  );
  v_order_id := (v_result->>'order_id')::uuid;

  -- Retirada é aprovada automaticamente e segue para a fila de impressão existente.
  update public.orders
     set order_type = 'PICKUP',
         delivery_address = null,
         status = 'APROVADO',
         approved_at = now(),
         approved_by = null,
         customer_phone = case when v_phone_missing then null else v_phone_digits end
   where id = v_order_id;

  return v_result;
end;
$function$;


revoke all on function public.create_delivery_order(text,text,text,text,boolean,integer,jsonb,text,boolean)
  from public, anon, authenticated;
grant execute on function public.create_delivery_order(text,text,text,text,boolean,integer,jsonb,text,boolean)
  to service_role;

revoke all on function public.create_customer_order(text,text,text,text,text,boolean,integer,jsonb,text,boolean)
  from public, anon, authenticated;
grant execute on function public.create_customer_order(text,text,text,text,text,boolean,integer,jsonb,text,boolean)
  to service_role;

commit;
