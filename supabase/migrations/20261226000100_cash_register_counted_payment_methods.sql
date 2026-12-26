-- Preserva as funções legadas e adiciona edição manual atômica e conferência por forma.
begin;

alter function public.edit_pending_delivery_order(uuid,text,text,text,text,boolean,integer,text,jsonb)
  rename to edit_pending_delivery_order_legacy;
alter function public.edit_salon_order(uuid,text,text,jsonb)
  rename to edit_salon_order_legacy;

create or replace function public.edit_pending_delivery_order(
 p_order_id uuid,p_customer_name text,p_customer_phone text,p_delivery_address text,
 p_payment_method text,p_needs_change boolean,p_change_for_cents integer,
 p_customer_notes text,p_items jsonb,p_manual_total_cents integer default null
) returns jsonb
language plpgsql security definer set search_path=public,private,pg_temp as $$
declare v_result jsonb; v_order public.orders%rowtype; v_old_total integer;
begin
 select total_cents into v_old_total from public.orders where id=p_order_id for update;
 if not found then raise exception 'Pedido não encontrado.'; end if;
 if p_manual_total_cents is not null and (p_manual_total_cents<0 or p_manual_total_cents>10000000) then
   raise exception 'O total manual deve estar entre R$ 0,00 e R$ 100.000,00.';
 end if;
 v_result:=public.edit_pending_delivery_order_legacy(
  p_order_id,p_customer_name,p_customer_phone,p_delivery_address,p_payment_method,
  p_needs_change,p_change_for_cents,p_customer_notes,p_items);
 if p_manual_total_cents is not null then
  select * into v_order from public.orders where id=p_order_id for update;
  if not found or v_order.order_type not in ('DELIVERY'::public.order_type,'PICKUP'::public.order_type)
    or v_order.status not in ('RECEBIDO'::public.order_status,'AGUARDANDO_APROVACAO'::public.order_status)
    or v_order.payment_status='PAGO' or v_order.paid_at is not null
    or v_order.status='ENTREGUE'::public.order_status then
    raise exception 'O total manual só pode ser aplicado a pedidos ainda não pagos e aguardando aprovação.';
  end if;
  update public.orders set total_cents=p_manual_total_cents where id=p_order_id;
  insert into public.audit_log(actor_user_id,action,entity_type,entity_id,details)
  values(auth.uid(),'ORDER_MANUAL_TOTAL_EDITED','order',p_order_id,
    jsonb_build_object('order_type',v_order.order_type,'old_total_cents',v_old_total,
      'new_total_cents',p_manual_total_cents,'source','delivery_editor'));
  v_result:=v_result||jsonb_build_object('total_cents',p_manual_total_cents,'manual_total',true);
 end if;
 return v_result;
end; $$;

create or replace function public.edit_salon_order(
 p_order_id uuid,p_customer_name text,p_customer_notes text,p_items jsonb,
 p_manual_total_cents integer default null
) returns jsonb
language plpgsql security definer set search_path=public,private,pg_temp as $$
declare v_result jsonb; v_order public.orders%rowtype; v_old_total integer;
begin
 select total_cents into v_old_total from public.orders where id=p_order_id for update;
 if not found then raise exception 'Pedido não encontrado.'; end if;
 if p_manual_total_cents is not null and (p_manual_total_cents<0 or p_manual_total_cents>10000000) then
   raise exception 'O total manual deve estar entre R$ 0,00 e R$ 100.000,00.';
 end if;
 v_result:=public.edit_salon_order_legacy(p_order_id,p_customer_name,p_customer_notes,p_items);
 if p_manual_total_cents is not null then
  select * into v_order from public.orders where id=p_order_id for update;
  if not found or v_order.order_type<>'SALAO'::public.order_type
    or v_order.status in ('CANCELADO'::public.order_status,'ENTREGUE'::public.order_status)
    or v_order.payment_status='PAGO' or v_order.paid_at is not null then
    raise exception 'O total manual só pode ser aplicado a pedidos do salão ativos e ainda não pagos.';
  end if;
  update public.orders set total_cents=p_manual_total_cents where id=p_order_id;
  insert into public.audit_log(actor_user_id,action,entity_type,entity_id,details)
  values(auth.uid(),'ORDER_MANUAL_TOTAL_EDITED','order',p_order_id,
    jsonb_build_object('order_type',v_order.order_type,'old_total_cents',v_old_total,
      'new_total_cents',p_manual_total_cents,'source','salon_editor'));
  v_result:=v_result||jsonb_build_object('total_cents',p_manual_total_cents,'manual_total',true);
 end if;
 return v_result;
end; $$;

alter table public.cash_register_sessions
 add column if not exists counted_cash_received_cents bigint,
 add column if not exists counted_pix_received_cents bigint,
 add column if not exists counted_card_received_cents bigint,
 add column if not exists counted_methods_total_cents bigint,
 add column if not exists methods_total_difference_cents bigint;

create or replace function public.close_cash_register_v2(
 p_session_id uuid,p_counted_cash_cents bigint,p_counted_pix_cents bigint,
 p_counted_card_cents bigint,p_closing_note text default null
) returns jsonb
language plpgsql security definer set search_path=public,private,pg_temp as $$
declare
 v_session public.cash_register_sessions%rowtype;
 v_result jsonb;
 v_cash_sales_counted bigint;
 v_methods_counted bigint;
 v_methods_expected bigint;
 v_methods_difference bigint;
 v_daily_cash bigint:=0;
begin
 if p_counted_cash_cents is null or p_counted_pix_cents is null or p_counted_card_cents is null
   or least(p_counted_cash_cents,p_counted_pix_cents,p_counted_card_cents)<0
   or greatest(p_counted_cash_cents,p_counted_pix_cents,p_counted_card_cents)>1000000000 then
   raise exception 'Informe valores válidos para Dinheiro, Pix e Cartão.';
 end if;
 select * into v_session from public.cash_register_sessions where id=p_session_id;
 if not found then raise exception 'Abertura de caixa não encontrada.'; end if;
 if p_counted_cash_cents < coalesce(v_session.opening_cash_cents,0) then
   raise exception 'O dinheiro contado não pode ser menor que o valor inicial do caixa.';
 end if;

 -- A rotina original continua sendo a fonte do cálculo do dinheiro esperado após diárias.
 v_result:=public.close_cash_register_v2(p_session_id,p_counted_cash_cents,p_closing_note);
 if coalesce((v_result->>'already_closed')::boolean,false) then return v_result; end if;

 select * into v_session from public.cash_register_sessions where id=p_session_id;
 select coalesce(sum(amount_cents) filter(where payment_method='CASH'),0)::bigint
 into v_daily_cash from public.staff_daily_payments where cash_register_session_id=p_session_id;

 -- Dinheiro de vendas = dinheiro físico contado antes das diárias menos o fundo inicial.
 v_cash_sales_counted:=p_counted_cash_cents-coalesce(v_session.opening_cash_cents,0);
 v_methods_counted:=v_cash_sales_counted+p_counted_pix_cents+p_counted_card_cents;
 v_methods_expected:=coalesce(v_session.cash_sales_cents,0)+coalesce(v_session.pix_sales_cents,0)+coalesce(v_session.card_sales_cents,0);
 v_methods_difference:=v_methods_counted-v_methods_expected;

 update public.cash_register_sessions
 set counted_cash_received_cents=v_cash_sales_counted,
     counted_pix_received_cents=p_counted_pix_cents,
     counted_card_received_cents=p_counted_card_cents,
     counted_methods_total_cents=v_methods_counted,
     methods_total_difference_cents=v_methods_difference,
     close_status=case when coalesce(difference_cents,0)=0 and v_methods_difference=0 then 'CONFERIDO' else 'DIVERGENCIA' end
 where id=p_session_id;

 insert into public.audit_log(actor_user_id,action,entity_type,entity_id,details)
 values(auth.uid(),'CASH_REGISTER_METHODS_RECONCILED','cash_register',p_session_id,
  jsonb_build_object('cash_physical_before_staff_payments_cents',p_counted_cash_cents,
   'opening_cash_cents',v_session.opening_cash_cents,'counted_cash_sales_cents',v_cash_sales_counted,
   'counted_pix_cents',p_counted_pix_cents,'counted_card_cents',p_counted_card_cents,
   'expected_cash_sales_cents',v_session.cash_sales_cents,'expected_pix_sales_cents',v_session.pix_sales_cents,
   'expected_card_sales_cents',v_session.card_sales_cents,'methods_difference_cents',v_methods_difference,
   'staff_cash_payments_cents',v_daily_cash,'expected_cash_after_staff_payments_cents',v_session.expected_cash_cents,
   'counted_cash_after_staff_payments_cents',v_session.counted_cash_cents));

 return v_result||jsonb_build_object(
  'counted_cash_received_cents',v_cash_sales_counted,
  'counted_pix_received_cents',p_counted_pix_cents,
  'counted_card_received_cents',p_counted_card_cents,
  'counted_methods_total_cents',v_methods_counted,
  'expected_methods_total_cents',v_methods_expected,
  'methods_total_difference_cents',v_methods_difference,
  'close_status',case when coalesce(v_session.difference_cents,0)=0 and v_methods_difference=0 then 'CONFERIDO' else 'DIVERGENCIA' end);
end; $$;

revoke all on function public.edit_pending_delivery_order(uuid,text,text,text,text,boolean,integer,text,jsonb,integer) from public,anon;
revoke all on function public.edit_salon_order(uuid,text,text,jsonb,integer) from public,anon;
revoke all on function public.close_cash_register_v2(uuid,bigint,bigint,bigint,text) from public,anon;
grant execute on function public.edit_pending_delivery_order(uuid,text,text,text,text,boolean,integer,text,jsonb,integer) to authenticated;
grant execute on function public.edit_salon_order(uuid,text,text,jsonb,integer) to authenticated;
grant execute on function public.close_cash_register_v2(uuid,bigint,bigint,bigint,text) to authenticated;
commit;