
-- Permissões específicas do funcionário do salão:
-- disponibilidade de produtos/acompanhamentos e edição/exclusão segura de pedidos SALAO.
create or replace function public.get_salon_staff_menu()
returns jsonb language plpgsql stable security definer
set search_path=public,private,pg_temp as $$
begin
 if (select auth.uid()) is null or not (private.is_active_admin() or private.has_staff_role('SALON')) then
  raise exception 'Acesso restrito à equipe do salão.';
 end if;
 return jsonb_build_object(
  'products',coalesce((select jsonb_agg(jsonb_build_object(
   'id',p.id,'name',p.name,'category_name',c.name,'active',p.active,'available',p.stock_quantity>0
  ) order by c.sort_order,p.name) from public.products p left join public.categories c on c.id=p.category_id),'[]'::jsonb),
  'accompaniments',coalesce((select jsonb_agg(jsonb_build_object('name',g.name,'active',g.is_active) order by g.name)
   from (select min(trim(pa.name)) name,bool_and(pa.active) is_active from public.product_accompaniments pa group by lower(trim(pa.name))) g),'[]'::jsonb)
 );
end; $$;
revoke all on function public.get_salon_staff_menu() from public,anon;
grant execute on function public.get_salon_staff_menu() to authenticated;

create or replace function public.set_salon_product_active(p_product_id uuid,p_active boolean)
returns boolean language plpgsql security definer set search_path=public,private,pg_temp as $$
declare v_count integer;
begin
 if (select auth.uid()) is null or not (private.is_active_admin() or private.has_staff_role('SALON')) then raise exception 'Acesso restrito à equipe do salão.'; end if;
 if p_product_id is null or p_active is null then raise exception 'Produto ou disponibilidade inválidos.'; end if;
 update public.products set active=p_active,updated_at=now() where id=p_product_id;
 get diagnostics v_count=row_count;
 if v_count=0 then raise exception 'Produto não encontrado.'; end if;
 return true;
end; $$;
revoke all on function public.set_salon_product_active(uuid,boolean) from public,anon;
grant execute on function public.set_salon_product_active(uuid,boolean) to authenticated;

create or replace function public.set_salon_accompaniment_active(p_name text,p_active boolean)
returns integer language plpgsql security definer set search_path=public,private,pg_temp as $$
declare v_count integer;
begin
 if (select auth.uid()) is null or not (private.is_active_admin() or private.has_staff_role('SALON')) then raise exception 'Acesso restrito à equipe do salão.'; end if;
 if length(trim(coalesce(p_name,'')))<1 or length(trim(p_name))>100 or p_active is null then raise exception 'Acompanhamento ou disponibilidade inválidos.'; end if;
 update public.product_accompaniments set active=p_active where lower(trim(name))=lower(trim(p_name));
 get diagnostics v_count=row_count;
 if v_count=0 then raise exception 'Acompanhamento não encontrado.'; end if;
 return v_count;
end; $$;
revoke all on function public.set_salon_accompaniment_active(text,boolean) from public,anon;
grant execute on function public.set_salon_accompaniment_active(text,boolean) to authenticated;

create or replace function public.get_salon_order_for_edit(p_order_id uuid)
returns jsonb language plpgsql stable security definer set search_path=public,private,pg_temp as $$
declare v_order public.orders%rowtype; v_items jsonb;
begin
 if (select auth.uid()) is null or not (private.is_active_admin() or private.has_staff_role('SALON')) then raise exception 'Acesso restrito à equipe do salão.'; end if;
 select * into v_order from public.orders where id=p_order_id and order_type='SALAO'::public.order_type;
 if not found then raise exception 'Pedido do salão não encontrado.'; end if;
 if v_order.status='CANCELADO'::public.order_status or v_order.payment_status='PAGO' then raise exception 'Somente pedidos ativos e ainda não pagos podem ser editados.'; end if;
 select coalesce(jsonb_agg(jsonb_build_object(
  'product_id',oi.product_id,'product_name',oi.product_name_snapshot,'quantity',oi.quantity,'notes',coalesce(oi.notes,''),
  'accompaniments_by_unit',coalesce((select jsonb_agg(coalesce((select jsonb_agg(oia.accompaniment_name order by oia.accompaniment_name)
   from public.order_item_accompaniments oia where oia.order_item_id=oi.id and oia.unit_index=u.unit_index),'[]'::jsonb) order by u.unit_index)
   from generate_series(1,oi.quantity) as u(unit_index)),'[]'::jsonb)
 ) order by oi.id),'[]'::jsonb) into v_items from public.order_items oi where oi.order_id=p_order_id;
 return jsonb_build_object('order',jsonb_build_object('id',v_order.id,'order_number',v_order.order_number,'customer_name',v_order.customer_name,'customer_notes',v_order.customer_notes),'items',v_items);
end; $$;
revoke all on function public.get_salon_order_for_edit(uuid) from public,anon;
grant execute on function public.get_salon_order_for_edit(uuid) to authenticated;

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
 if (select count(distinct (x->>'product_id')::uuid) from jsonb_array_elements(p_items) x)<>jsonb_array_length(p_items) then raise exception 'Há produtos repetidos no pedido.'; end if;

 for v_item in select value from jsonb_array_elements(p_items) loop
  if coalesce(v_item->>'quantity','') !~ '^[0-9]+$' then raise exception 'Quantidade inválida.'; end if;
  v_product_id:=(v_item->>'product_id')::uuid; v_qty:=(v_item->>'quantity')::integer;
  if v_qty<1 or v_qty>20 then raise exception 'Quantidade deve ficar entre 1 e 20.'; end if;
  select exists(select 1 from public.order_items oi where oi.order_id=p_order_id and oi.product_id=v_product_id) into v_was_in_order;
  select name,price_cents,stock_quantity,active into v_name,v_price,v_stock,v_active from public.products where id=v_product_id;
  if not found then raise exception 'Produto não encontrado.'; end if;
  if not v_was_in_order and v_active is not true then raise exception 'O produto % está desativado.',v_name; end if;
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
 delete from public.print_jobs where order_id=p_order_id;
 delete from public.orders where id=p_order_id;
 return true;
end; $$;
revoke all on function public.delete_staff_order(uuid) from public,anon;
grant execute on function public.delete_staff_order(uuid) to authenticated;
