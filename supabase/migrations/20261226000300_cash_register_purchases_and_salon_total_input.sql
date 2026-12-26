-- Registra compras no fechamento e expõe os valores no PDF diário.
-- Compras com dinheiro do caixa reduzem o dinheiro esperado; compras do dia são informativas.
-- Também inclui o total atual do pedido na carga de edição do salão.
begin;

alter table public.cash_register_sessions
  add column if not exists day_purchases_cents bigint,
  add column if not exists cashbox_purchases_cents bigint;

create or replace function public.get_salon_order_for_edit(p_order_id uuid)
returns jsonb language plpgsql stable security definer
set search_path=public,private,pg_temp as $$
declare v_order public.orders%rowtype; v_items jsonb;
begin
 if (select auth.uid()) is null or not (private.is_active_admin() or private.has_staff_role('SALON')) then
  raise exception 'Acesso restrito à equipe do salão.';
 end if;
 select * into v_order from public.orders where id=p_order_id and order_type='SALAO'::public.order_type;
 if not found then raise exception 'Pedido do salão não encontrado.'; end if;
 if v_order.status='CANCELADO'::public.order_status or v_order.payment_status='PAGO' then
  raise exception 'Somente pedidos ativos e ainda não pagos podem ser editados.';
 end if;
 select coalesce(jsonb_agg(jsonb_build_object(
  'product_id',oi.product_id,'product_name',oi.product_name_snapshot,'quantity',oi.quantity,'notes',coalesce(oi.notes,''),
  'accompaniments_by_unit',coalesce((select jsonb_agg(coalesce((select jsonb_agg(oia.accompaniment_name order by oia.accompaniment_name)
   from public.order_item_accompaniments oia where oia.order_item_id=oi.id and oia.unit_index=u.unit_index),'[]'::jsonb) order by u.unit_index)
   from generate_series(1,oi.quantity) as u(unit_index)),'[]'::jsonb)
 ) order by oi.id),'[]'::jsonb) into v_items from public.order_items oi where oi.order_id=p_order_id;
 return jsonb_build_object('order',jsonb_build_object(
  'id',v_order.id,'order_number',v_order.order_number,'customer_name',v_order.customer_name,
  'customer_notes',v_order.customer_notes,'total_cents',v_order.total_cents
 ),'items',v_items);
end; $$;

revoke all on function public.get_salon_order_for_edit(uuid) from public,anon;
grant execute on function public.get_salon_order_for_edit(uuid) to authenticated;

create or replace function public.close_cash_register_with_purchases(
 p_session_id uuid,p_counted_cash_cents bigint,p_counted_pix_cents bigint,
 p_counted_card_cents bigint,p_closing_note text default null,
 p_day_purchases_cents bigint default 0,p_cashbox_purchases_cents bigint default 0
) returns jsonb
language plpgsql security definer set search_path=public,private,pg_temp as $$
declare
 v_result jsonb;
 v_session public.cash_register_sessions%rowtype;
 v_staff_cash_payments bigint:=0;
 v_expected_cash bigint:=0;
 v_difference bigint:=0;
 v_counted_cash_sales bigint:=0;
 v_counted_methods_total bigint:=0;
 v_methods_expected bigint:=0;
 v_methods_difference bigint:=0;
 v_close_status text;
begin
 if auth.uid() is null then raise exception 'Entre com sua conta antes de fechar o caixa.'; end if;
 if p_day_purchases_cents is null or p_cashbox_purchases_cents is null
   or least(p_day_purchases_cents,p_cashbox_purchases_cents)<0
   or greatest(p_day_purchases_cents,p_cashbox_purchases_cents)>1000000000 then
  raise exception 'Informe valores válidos para as compras.';
 end if;
 v_result:=public.close_cash_register_v2(
  p_session_id,p_counted_cash_cents,p_counted_pix_cents,p_counted_card_cents,p_closing_note
 );
 if coalesce((v_result->>'already_closed')::boolean,false) then return v_result; end if;

 select * into v_session
 from public.cash_register_sessions
 where id=p_session_id
 for update;
 if not found then raise exception 'Abertura de caixa não encontrada.'; end if;

 select coalesce(sum(amount_cents),0)::bigint
 into v_staff_cash_payments
 from public.staff_daily_payments
 where cash_register_session_id=p_session_id and payment_method='CASH';

 -- A compra paga com o dinheiro do caixa reduz o saldo físico esperado.
 v_expected_cash:=coalesce(v_session.expected_cash_cents,0)-p_cashbox_purchases_cents;
 v_difference:=p_counted_cash_cents-v_expected_cash;

 -- Recompõe a compra ao dinheiro contado para comparar as formas de pagamento
 -- com o valor bruto das vendas, sem classificar a compra como venda.
 v_counted_cash_sales:=p_counted_cash_cents-coalesce(v_session.opening_cash_cents,0)
   +p_cashbox_purchases_cents+v_staff_cash_payments;
 v_counted_methods_total:=v_counted_cash_sales+p_counted_pix_cents+p_counted_card_cents;
 v_methods_expected:=coalesce(v_session.cash_sales_cents,0)
   +coalesce(v_session.pix_sales_cents,0)+coalesce(v_session.card_sales_cents,0);
 v_methods_difference:=v_counted_methods_total-v_methods_expected;
 v_close_status:=case when v_difference=0 and v_methods_difference=0
   then 'CONFERIDO' else 'DIVERGENCIA' end;

 update public.cash_register_sessions
 set day_purchases_cents=p_day_purchases_cents,
     cashbox_purchases_cents=p_cashbox_purchases_cents,
     expected_cash_cents=v_expected_cash,
     difference_cents=v_difference,
     counted_cash_received_cents=v_counted_cash_sales,
     counted_methods_total_cents=v_counted_methods_total,
     methods_total_difference_cents=v_methods_difference,
     close_status=v_close_status
 where id=p_session_id;

 insert into public.audit_log(actor_user_id,action,entity_type,entity_id,details)
 values(auth.uid(),'CASH_REGISTER_PURCHASES_RECORDED','cash_register',p_session_id,
  jsonb_build_object('day_purchases_cents',p_day_purchases_cents,
   'cashbox_purchases_cents',p_cashbox_purchases_cents,
   'expected_cash_before_purchases_cents',v_session.expected_cash_cents,
   'expected_cash_after_purchases_cents',v_expected_cash,
   'difference_cents',v_difference,
   'counted_cash_received_adjusted_for_purchases_cents',v_counted_cash_sales,
   'staff_cash_payments_cents',v_staff_cash_payments));
 return v_result||jsonb_build_object(
  'day_purchases_cents',p_day_purchases_cents,
  'cashbox_purchases_cents',p_cashbox_purchases_cents,
  'expected_cash_cents',v_expected_cash,
  'difference_cents',v_difference,
  'methods_total_difference_cents',v_methods_difference,
  'close_status',v_close_status);
end; $;

revoke all on function public.close_cash_register_with_purchases(uuid,bigint,bigint,bigint,text,bigint,bigint) from public,anon;
grant execute on function public.close_cash_register_with_purchases(uuid,bigint,bigint,bigint,text,bigint,bigint) to authenticated;

create or replace function public.get_cash_register_audit(p_start_date date,p_end_date date)
returns jsonb
language plpgsql
security definer
set search_path = public, private, pg_temp
as $$
declare v_result jsonb;
begin
  if (select auth.uid()) is null or not private.is_active_admin() then
    raise exception 'Acesso restrito ao administrador.';
  end if;
  if p_start_date is null or p_end_date is null or p_end_date < p_start_date or p_end_date-p_start_date > 366 then
    raise exception 'Informe um período válido de até 1 ano.';
  end if;

  select coalesce(jsonb_agg(to_jsonb(x) order by x.opened_at desc),'[]'::jsonb)
    into v_result
  from (
    select s.id,s.role,s.opened_at,s.opening_cash_cents,s.closed_at,
      s.cash_sales_cents,s.pix_sales_cents,s.card_sales_cents,s.other_sales_cents,
      s.total_sales_cents,s.paid_order_count,s.expected_cash_cents,s.counted_cash_cents,
      s.expected_total_received_cents,s.counted_total_received_cents,s.total_received_difference_cents,
      s.counted_cash_received_cents,s.counted_pix_received_cents,s.counted_card_received_cents,
      s.counted_methods_total_cents,s.methods_total_difference_cents,
      s.day_purchases_cents,s.cashbox_purchases_cents,
      s.difference_cents,s.close_status,s.closing_note,
      coalesce(nullif(open_user.raw_user_meta_data->>'display_name',''),
        nullif(open_admin.display_name,''),open_user.email,s.user_id::text) as opened_by_name,
      open_user.email as opened_by_email,
      coalesce(nullif(close_user.raw_user_meta_data->>'display_name',''),
        nullif(close_admin.display_name,''),close_user.email) as closed_by_name,
      close_user.email as closed_by_email
    from public.cash_register_sessions s
    left join auth.users open_user on open_user.id=s.user_id
    left join public.admin_profiles open_admin on open_admin.user_id=s.user_id
    left join auth.users close_user on close_user.id=s.closed_by
    left join public.admin_profiles close_admin on close_admin.user_id=s.closed_by
    where s.opened_at >= (p_start_date::timestamp at time zone 'America/Sao_Paulo')
      and s.opened_at < ((p_end_date+1)::timestamp at time zone 'America/Sao_Paulo')
    order by s.opened_at desc
    limit 500
  ) x;
  return v_result;
end;
$$;

revoke all on function public.get_cash_register_audit(date,date) from public,anon;
grant execute on function public.get_cash_register_audit(date,date) to authenticated;


commit;
