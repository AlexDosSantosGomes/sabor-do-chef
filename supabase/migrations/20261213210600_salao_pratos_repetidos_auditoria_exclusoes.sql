-- Permite repetir o mesmo prato no pedido do salão e audita exclusões definitivas.
begin;

create or replace function private.create_salon_individual_order(
  p_table_id uuid,
  p_customer_name text,
  p_payment_method text,
  p_needs_change boolean,
  p_change_for_cents integer,
  p_items jsonb,
  p_customer_notes text,
  p_request_id uuid,
  p_source text
)
returns jsonb
language plpgsql
security definer
set search_path = public, private, pg_temp
as $fn$
declare
  v_item jsonb;
  v_product_id uuid;
  v_qty integer;
  v_total_product_qty integer;
  v_name text;
  v_price integer;
  v_stock integer;
  v_active boolean;
  v_total integer := 0;
  v_order_id uuid;
  v_order_number bigint;
  v_order_item_id uuid;
  v_notes text;
  v_sides_by_unit jsonb;
  v_unit_sides jsonb;
  v_side text;
  v_side_count integer;
  v_unit_index integer;
  v_existing public.orders%rowtype;
begin
  if p_source not in ('CLIENT_QR','STAFF') then
    raise exception 'Origem de pedido inválida.';
  end if;
  if p_source = 'STAFF' and (
    (select auth.uid()) is null
    or not (private.is_active_admin() or private.has_staff_role('SALON'))
  ) then
    raise exception 'Acesso restrito à equipe do salão.';
  end if;
  if p_table_id is null or not exists (
    select 1 from public.restaurant_tables
    where id = p_table_id and active = true
  ) then
    raise exception 'Mesa inválida ou desativada.';
  end if;
  if p_customer_name is null or length(trim(p_customer_name)) < 2
     or length(trim(p_customer_name)) > 100 then
    raise exception 'Informe o nome do cliente (2 a 100 caracteres).';
  end if;
  if p_payment_method is null or p_payment_method not in ('CASH','PIX','CARD') then
    raise exception 'Selecione Dinheiro, Pix ou Cartão.';
  end if;
  if p_request_id is null then
    raise exception 'Identificador de envio ausente. Atualize a página e tente novamente.';
  end if;
  if length(coalesce(p_customer_notes,'')) > 300 then
    raise exception 'A observação deve ter até 300 caracteres.';
  end if;

  -- Reenvio do mesmo identificador devolve o pedido já criado, sem duplicar estoque ou impressão.
  select * into v_existing from public.orders where client_request_id = p_request_id;
  if found then
    if v_existing.order_type <> 'SALAO'::public.order_type or v_existing.table_id <> p_table_id then
      raise exception 'Identificador de pedido já utilizado.';
    end if;
    return jsonb_build_object(
      'order_id', v_existing.id,
      'order_number', v_existing.order_number,
      'table_id', v_existing.table_id,
      'total_cents', v_existing.total_cents,
      'status', v_existing.status,
      'already_created', true,
      'print_queued', true
    );
  end if;

  if coalesce(jsonb_typeof(p_items),'') <> 'array'
     or jsonb_array_length(p_items) < 1 or jsonb_array_length(p_items) > 30 then
    raise exception 'Adicione entre 1 e 30 produtos.';
  end if;
  -- Produtos repetidos são válidos: cada unidade pode ter observações e acompanhamentos próprios.

  for v_item in
    select value from jsonb_array_elements(p_items)
    order by (value->>'product_id')::uuid
  loop
    if coalesce(v_item->>'quantity','') !~ '^[0-9]+$' then
      raise exception 'Quantidade inválida.';
    end if;
    v_product_id := (v_item->>'product_id')::uuid;
    v_qty := (v_item->>'quantity')::integer;
    if v_qty < 1 or v_qty > 20 then raise exception 'Quantidade deve ficar entre 1 e 20.'; end if;

    select name, price_cents, stock_quantity, active
      into v_name, v_price, v_stock, v_active
      from public.products where id = v_product_id for update;
    if not found then
      raise exception 'Produto indisponível ou estoque insuficiente: %.', coalesce(v_name,'produto');
    end if;
    select coalesce(sum((x->>'quantity')::integer),0)::integer
      into v_total_product_qty
      from jsonb_array_elements(p_items) x
     where (x->>'product_id')::uuid = v_product_id;
    if v_total_product_qty > 20 then
      raise exception 'A quantidade total de cada produto deve ser de no máximo 20 unidades.';
    end if;
    if v_active is not true or v_stock < v_total_product_qty then
      raise exception 'Produto indisponível ou estoque insuficiente: %.', coalesce(v_name,'produto');
    end if;

    if v_item ? 'accompaniments_by_unit' then
      v_sides_by_unit := v_item->'accompaniments_by_unit';
    else
      v_sides_by_unit := '[]'::jsonb;
      for v_unit_index in 1..v_qty loop
        v_sides_by_unit := v_sides_by_unit || jsonb_build_array(coalesce(v_item->'accompaniments','[]'::jsonb));
      end loop;
    end if;
    if coalesce(jsonb_typeof(v_sides_by_unit),'') <> 'array'
       or jsonb_array_length(v_sides_by_unit) <> v_qty then
      raise exception 'As escolhas de acompanhamento não correspondem à quantidade de %.', v_name;
    end if;

    for v_unit_index in 1..v_qty loop
      v_unit_sides := v_sides_by_unit->(v_unit_index - 1);
      if coalesce(jsonb_typeof(v_unit_sides),'') <> 'array' then
        raise exception 'Escolhas de acompanhamento inválidas.';
      end if;
      v_side_count := jsonb_array_length(v_unit_sides);
      if v_side_count > 2 then raise exception 'Escolha no máximo 2 acompanhamentos por prato.'; end if;
      if exists(select 1 from jsonb_array_elements(v_unit_sides) s where jsonb_typeof(s) <> 'string') then
        raise exception 'Acompanhamento inválido.';
      end if;
      if (select count(distinct value) from jsonb_array_elements_text(v_unit_sides)) <> v_side_count then
        raise exception 'Acompanhamento repetido.';
      end if;
      for v_side in select value from jsonb_array_elements_text(v_unit_sides) loop
        if not exists (
          select 1 from public.product_accompaniments pa
          where pa.product_id = v_product_id and pa.active = true and pa.name = v_side
        ) then
          raise exception 'Acompanhamento não disponível para %: %.', v_name, v_side;
        end if;
      end loop;
    end loop;

    v_total := v_total + (v_price * v_qty);
    if v_total > 10000000 then raise exception 'Total excede o limite permitido.'; end if;
  end loop;

  if coalesce(p_needs_change,false) then
    if p_payment_method <> 'CASH' or p_change_for_cents is null or p_change_for_cents <= v_total then
      raise exception 'Para informar troco, escolha Dinheiro e informe um valor maior que o total.';
    end if;
  elsif p_change_for_cents is not null then
    raise exception 'Valor de troco não deve ser enviado quando não solicitado.';
  end if;

  insert into public.orders(
    order_type,status,table_id,dining_tab_id,customer_name,payment_method,
    total_cents,needs_change,change_for_cents,customer_notes,approved_at,
    order_source,client_request_id,payment_status
  ) values (
    'SALAO','APROVADO',p_table_id,null,trim(p_customer_name),p_payment_method,
    v_total,coalesce(p_needs_change,false),
    case when coalesce(p_needs_change,false) then p_change_for_cents else null end,
    nullif(trim(coalesce(p_customer_notes,'')),''),now(),
    p_source,p_request_id,'PENDENTE'
  ) returning id,order_number into v_order_id,v_order_number;

  for v_item in select value from jsonb_array_elements(p_items) loop
    v_product_id := (v_item->>'product_id')::uuid;
    v_qty := (v_item->>'quantity')::integer;
    if v_item ? 'accompaniments_by_unit' then
      v_sides_by_unit := v_item->'accompaniments_by_unit';
    else
      v_sides_by_unit := '[]'::jsonb;
      for v_unit_index in 1..v_qty loop
        v_sides_by_unit := v_sides_by_unit || jsonb_build_array(coalesce(v_item->'accompaniments','[]'::jsonb));
      end loop;
    end if;

    select name,price_cents into v_name,v_price from public.products where id=v_product_id;
    v_notes := nullif(trim(coalesce(v_item->>'notes','')),'');
    if length(coalesce(v_notes,'')) > 200 then raise exception 'Observação do item deve ter até 200 caracteres.'; end if;

    insert into public.order_items(order_id,product_id,product_name_snapshot,unit_price_cents,quantity,notes)
    values(v_order_id,v_product_id,v_name,v_price,v_qty,v_notes)
    returning id into v_order_item_id;

    for v_unit_index in 1..v_qty loop
      v_unit_sides := v_sides_by_unit->(v_unit_index - 1);
      for v_side in select value from jsonb_array_elements_text(v_unit_sides) loop
        insert into public.order_item_accompaniments(order_item_id,accompaniment_name,unit_index)
        values(v_order_item_id,v_side,v_unit_index);
      end loop;
    end loop;

    update public.products set stock_quantity=stock_quantity-v_qty,updated_at=now()
    where id=v_product_id;
  end loop;

  return jsonb_build_object(
    'order_id',v_order_id,'order_number',v_order_number,'table_id',p_table_id,
    'total_cents',v_total,'status','APROVADO','payment_status','PENDENTE','print_queued',true
  );
end;
$fn$;
revoke all on function private.create_salon_individual_order(uuid,text,text,boolean,integer,jsonb,text,uuid,text) from public,anon,authenticated;

create or replace function public.edit_salon_order(p_order_id uuid,p_customer_name text,p_customer_notes text,p_items jsonb)
returns jsonb language plpgsql security definer set search_path=public,private,pg_temp as $$
declare
 v_order public.orders%rowtype; v_item jsonb; v_product_id uuid; v_qty integer; v_name text; v_price integer;
 v_stock integer; v_active boolean; v_total integer:=0; v_order_item_id uuid; v_notes text;
 v_sides jsonb; v_unit_sides jsonb; v_side text; v_unit_index integer; v_side_count integer; v_was_in_order boolean;
begin
 if (select auth.uid()) is null or not (private.is_active_admin() or private.has_staff_role('SALON')) then raise exception 'Acesso restrito à equipe do salão.'; end if;
 select * into v_order from public.orders where id=p_order_id and order_type='SALAO'::public.order_type for update;
 if not found then raise exception 'Pedido do salão não encontrado.'; end if;
 if v_order.status='CANCELADO'::public.order_status or v_order.payment_status='PAGO' then raise exception 'Somente pedidos ativos e ainda não pagos podem ser editados.'; end if;
 if length(trim(coalesce(p_customer_name,'')))<2 or length(trim(p_customer_name))>100 then raise exception 'Informe o nome do cliente (2 a 100 caracteres).'; end if;
 if length(coalesce(p_customer_notes,''))>300 then raise exception 'A observação deve ter até 300 caracteres.'; end if;
 if coalesce(jsonb_typeof(p_items),'')<>'array' or jsonb_array_length(p_items)<1 or jsonb_array_length(p_items)>30 then raise exception 'O pedido precisa ter entre 1 e 30 itens.'; end if;
 -- Produtos repetidos são válidos e mantêm detalhes específicos por unidade.

 for v_item in select value from jsonb_array_elements(p_items) loop
  if coalesce(v_item->>'quantity','') !~ '^[0-9]+$' then raise exception 'Quantidade inválida.'; end if;
  v_product_id:=(v_item->>'product_id')::uuid; v_qty:=(v_item->>'quantity')::integer;
  if v_qty<1 or v_qty>20 then raise exception 'Quantidade deve ficar entre 1 e 20.'; end if;
  select exists(select 1 from public.order_items oi where oi.order_id=p_order_id and oi.product_id=v_product_id) into v_was_in_order;
  select p.name,p.price_cents,
         p.stock_quantity + coalesce((select sum(old_item.quantity)::integer
           from public.order_items old_item
           where old_item.order_id=p_order_id and old_item.product_id=v_product_id),0),
         p.active
    into v_name,v_price,v_stock,v_active
    from public.products p where p.id=v_product_id;
  if not found then raise exception 'Produto não encontrado.'; end if;
  if not v_was_in_order and v_active is not true then raise exception 'O produto % está desativado.',v_name; end if;
  if v_stock < (select coalesce(sum((x->>'quantity')::integer),0)
                  from jsonb_array_elements(p_items) x
                 where (x->>'product_id')::uuid=v_product_id) then
    raise exception 'Estoque insuficiente para %.',v_name;
  end if;
  v_sides:=coalesce(v_item->'accompaniments_by_unit','[]'::jsonb);
  if jsonb_typeof(v_sides)<>'array' or jsonb_array_length(v_sides) not in (0,v_qty) then raise exception 'A quantidade de acompanhamentos não corresponde ao item %.',v_name; end if;
  if jsonb_array_length(v_sides)=0 then v_sides:='[]'::jsonb; for v_unit_index in 1..v_qty loop v_sides:=v_sides||jsonb_build_array('[]'::jsonb); end loop; end if;
  for v_unit_index in 1..v_qty loop
   v_unit_sides:=v_sides->(v_unit_index-1);
   if jsonb_typeof(v_unit_sides)<>'array' then raise exception 'Acompanhamentos inválidos.'; end if;
   v_side_count:=jsonb_array_length(v_unit_sides);
   if v_side_count>2 then raise exception 'Escolha no máximo 2 acompanhamentos por unidade.'; end if;
   if (select count(distinct value) from jsonb_array_elements_text(v_unit_sides))<>v_side_count then raise exception 'Acompanhamento repetido.'; end if;
   for v_side in select value from jsonb_array_elements_text(v_unit_sides) loop
    if not exists(select 1 from public.product_accompaniments pa where pa.product_id=v_product_id and pa.name=v_side and pa.active=true)
     and not exists(select 1 from public.order_items oldoi join public.order_item_accompaniments olda on olda.order_item_id=oldoi.id
       where oldoi.order_id=p_order_id and oldoi.product_id=v_product_id and olda.accompaniment_name=v_side) then
     raise exception 'Acompanhamento não disponível para %: %.',v_name,v_side;
    end if;
   end loop;
  end loop;
 end loop;

 update public.products p set stock_quantity=p.stock_quantity+t.quantity,updated_at=now()
 from (select oi.product_id,sum(oi.quantity)::integer quantity from public.order_items oi where oi.order_id=p_order_id and oi.product_id is not null group by oi.product_id) t
 where p.id=t.product_id;
 delete from public.order_items where order_id=p_order_id;

 for v_item in select value from jsonb_array_elements(p_items) loop
  v_product_id:=(v_item->>'product_id')::uuid; v_qty:=(v_item->>'quantity')::integer; v_sides:=coalesce(v_item->'accompaniments_by_unit','[]'::jsonb);
  if jsonb_array_length(v_sides)=0 then v_sides:='[]'::jsonb; for v_unit_index in 1..v_qty loop v_sides:=v_sides||jsonb_build_array('[]'::jsonb); end loop; end if;
  select name,price_cents,stock_quantity into v_name,v_price,v_stock from public.products where id=v_product_id for update;
  if v_stock<v_qty then raise exception 'Estoque insuficiente para %.',v_name; end if;
  v_notes:=nullif(trim(coalesce(v_item->>'notes','')),''); if length(coalesce(v_notes,''))>200 then raise exception 'Observação do item deve ter até 200 caracteres.'; end if;
  insert into public.order_items(order_id,product_id,product_name_snapshot,unit_price_cents,quantity,notes)
   values(p_order_id,v_product_id,v_name,v_price,v_qty,v_notes) returning id into v_order_item_id;
  for v_unit_index in 1..v_qty loop
   for v_side in select value from jsonb_array_elements_text(v_sides->(v_unit_index-1)) loop
    insert into public.order_item_accompaniments(order_item_id,accompaniment_name,unit_index) values(v_order_item_id,v_side,v_unit_index);
   end loop;
  end loop;
  update public.products set stock_quantity=stock_quantity-v_qty,updated_at=now() where id=v_product_id;
  v_total:=v_total+(v_price*v_qty); if v_total>10000000 then raise exception 'Total excede o limite permitido.'; end if;
 end loop;
 update public.orders set customer_name=trim(p_customer_name),customer_notes=nullif(trim(coalesce(p_customer_notes,'')),''),total_cents=v_total where id=p_order_id;
 return jsonb_build_object('order_id',p_order_id,'total_cents',v_total,'updated',true);
end; $$;
revoke all on function public.edit_salon_order(uuid,text,text,jsonb) from public,anon;
grant execute on function public.edit_salon_order(uuid,text,text,jsonb) to authenticated;

create or replace function public.delete_staff_order(p_order_id uuid)
returns boolean language plpgsql security definer set search_path=public,private,pg_temp as $$
declare v_order public.orders%rowtype;
begin
 if (select auth.uid()) is null then raise exception 'É necessário entrar com uma conta autorizada.'; end if;
 select * into v_order from public.orders where id=p_order_id for update;
 if not found then raise exception 'Pedido não encontrado.'; end if;
 if v_order.order_type='SALAO'::public.order_type then
  if not (private.is_active_admin() or private.has_staff_role('SALON')) then raise exception 'Acesso restrito à equipe do salão.'; end if;
 elsif v_order.order_type in ('DELIVERY'::public.order_type,'PICKUP'::public.order_type) then
  if not (private.is_active_admin() or private.has_staff_role('DELIVERY')) then raise exception 'Acesso restrito à equipe de entrega.'; end if;
 else raise exception 'Tipo de pedido não permitido.'; end if;
 update public.products p set stock_quantity=p.stock_quantity+t.quantity,updated_at=now()
 from (select oi.product_id,sum(oi.quantity)::integer quantity from public.order_items oi where oi.order_id=p_order_id and oi.product_id is not null group by oi.product_id) t
 where p.id=t.product_id;
 insert into public.audit_log(actor_user_id,action,entity_type,entity_id,details)
 values (
  (select ap.user_id from public.admin_profiles ap where ap.user_id=(select auth.uid()) and ap.is_active=true),
  'ORDER_DELETED','order',p_order_id,
  jsonb_build_object(
   'order_number',v_order.order_number,
   'order_type',v_order.order_type::text,
   'status',v_order.status::text,
   'total_cents',v_order.total_cents,
   'created_at',v_order.created_at,
   'customer_name',v_order.customer_name,
   'payment_status',v_order.payment_status
  )
 );
 delete from public.print_jobs where order_id=p_order_id;
 delete from public.orders where id=p_order_id;
 return true;
end; $$;
revoke all on function public.delete_staff_order(uuid) from public,anon;
grant execute on function public.delete_staff_order(uuid) to authenticated;

commit;
