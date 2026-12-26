begin;

-- Recalcula e grava o total esperado de cada forma de pagamento usando os mesmos
-- pedidos válidos do relatório diário: salão, delivery e retirada, sem fiado.
create or replace function public.close_cash_register_v2(
 p_session_id uuid,p_counted_cash_cents bigint,p_closing_note text default null
) returns jsonb
language plpgsql
security definer
set search_path to 'public','private','pg_temp'
as $function$
declare
 v_session public.cash_register_sessions%rowtype;
 v_sales_total bigint:=0;
 v_cash_sales bigint:=0;
 v_pix_sales bigint:=0;
 v_card_sales bigint:=0;
 v_other_sales bigint:=0;
 v_cash_payments bigint:=0;
 v_pix_payments bigint:=0;
 v_expected_cash bigint:=0;
 v_counted_after_payments bigint:=0;
 v_difference bigint:=0;
 v_result jsonb;
 v_day_start timestamptz;
 v_day_end timestamptz;
 v_order_count integer:=0;
begin
 if auth.uid() is null then raise exception 'Entre com sua conta antes de fechar o caixa.'; end if;
 if p_counted_cash_cents is null or p_counted_cash_cents<0 or p_counted_cash_cents>1000000000 then
  raise exception 'Informe o total em dinheiro contado antes dos pagamentos dos funcionários.';
 end if;
 if length(coalesce(p_closing_note,''))>300 then raise exception 'A observação deve ter até 300 caracteres.'; end if;

 select * into v_session from public.cash_register_sessions where id=p_session_id for update;
 if not found then raise exception 'Abertura de caixa não encontrada.'; end if;
 if v_session.closed_at is not null then
  return jsonb_build_object('id',v_session.id,'already_closed',true,'close_status',v_session.close_status,
   'expected_cash_cents',v_session.expected_cash_cents,'counted_cash_cents',v_session.counted_cash_cents,
   'difference_cents',v_session.difference_cents,
   'expected_methods_total_cents',coalesce(v_session.cash_sales_cents,0)+coalesce(v_session.pix_sales_cents,0)+coalesce(v_session.card_sales_cents,0)+coalesce(v_session.other_sales_cents,0));
 end if;
 if v_session.user_id<>auth.uid() and not private.is_active_admin() then
  raise exception 'Você só pode fechar o caixa do seu próprio login.';
 end if;
 if v_session.role not in ('ADMIN','SALON') then raise exception 'Este caixa não pertence a uma operação autorizada.'; end if;
 if not private.is_active_admin() and not private.has_staff_role('SALON') then
  raise exception 'O fechamento de caixa está disponível apenas para o administrador e funcionários do salão.';
 end if;

 v_day_start:=date_trunc('day',v_session.opened_at at time zone 'America/Sao_Paulo') at time zone 'America/Sao_Paulo';
 v_day_end:=v_day_start+interval '1 day';

 select
  coalesce(sum(o.total_cents) filter(where upper(coalesce(o.paid_payment_method,o.payment_method,'')) in ('CASH','DINHEIRO')),0)::bigint,
  coalesce(sum(o.total_cents) filter(where upper(coalesce(o.paid_payment_method,o.payment_method,''))='PIX'),0)::bigint,
  coalesce(sum(o.total_cents) filter(where upper(coalesce(o.paid_payment_method,o.payment_method,'')) in ('CARD','CARTAO','CARTÃO')),0)::bigint,
  coalesce(sum(o.total_cents) filter(where upper(coalesce(o.paid_payment_method,o.payment_method,'')) not in ('CASH','DINHEIRO','PIX','CARD','CARTAO','CARTÃO')),0)::bigint,
  coalesce(sum(o.total_cents),0)::bigint,
  count(*)::integer
 into v_cash_sales,v_pix_sales,v_card_sales,v_other_sales,v_sales_total,v_order_count
 from public.orders o
 where o.status<>'CANCELADO'::public.order_status
  and coalesce(o.is_fiado,false)=false
  and (
   (o.order_type='SALAO'::public.order_type and o.paid_at>=v_day_start and o.paid_at<v_day_end)
   or
   (o.order_type in ('DELIVERY'::public.order_type,'PICKUP'::public.order_type)
    and o.status='ENTREGUE'::public.order_status
    and coalesce(o.paid_at,o.created_at)>=v_day_start
    and coalesce(o.paid_at,o.created_at)<v_day_end)
  );

 select
  coalesce(sum(amount_cents) filter(where payment_method='CASH'),0)::bigint,
  coalesce(sum(amount_cents) filter(where payment_method='PIX'),0)::bigint
 into v_cash_payments,v_pix_payments
 from public.staff_daily_payments
 where cash_register_session_id=p_session_id;

 v_expected_cash:=v_session.opening_cash_cents+v_cash_sales-v_cash_payments;
 v_counted_after_payments:=p_counted_cash_cents-v_cash_payments;
 v_difference:=v_counted_after_payments-v_expected_cash;

 -- Preserva validações, fechamento do registro e captura separada de recebimentos de convênios.
 v_result:=public.close_cash_register(p_session_id,v_sales_total,p_closing_note);
 if coalesce((v_result->>'already_closed')::boolean,false) then return v_result; end if;

 update public.cash_register_sessions
 set cash_sales_cents=v_cash_sales,
     pix_sales_cents=v_pix_sales,
     card_sales_cents=v_card_sales,
     other_sales_cents=v_other_sales,
     total_sales_cents=v_sales_total,
     paid_order_count=v_order_count,
     expected_cash_cents=v_expected_cash,
     counted_cash_cents=v_counted_after_payments,
     difference_cents=v_difference,
     close_status=case when v_difference=0 then 'CONFERIDO' else 'DIVERGENCIA' end
 where id=p_session_id;

 insert into public.audit_log(actor_user_id,action,entity_type,entity_id,details)
 values(auth.uid(),'CASH_REGISTER_SALES_METHODS_RECONCILED','cash_register',p_session_id,
  jsonb_build_object('cash_sales_cents',v_cash_sales,'pix_sales_cents',v_pix_sales,
   'card_sales_cents',v_card_sales,'other_sales_cents',v_other_sales,
   'total_sales_cents',v_sales_total,'paid_order_count',v_order_count,
   'expected_cash_cents',v_expected_cash,'counted_cash_after_staff_payments_cents',v_counted_after_payments,
   'staff_cash_payments_cents',v_cash_payments,'staff_pix_payments_cents',v_pix_payments,
   'difference_cents',v_difference));

 return v_result||jsonb_build_object('cash_sales_cents',v_cash_sales,'pix_sales_cents',v_pix_sales,
  'card_sales_cents',v_card_sales,'other_sales_cents',v_other_sales,'total_sales_cents',v_sales_total,
  'paid_order_count',v_order_count,'expected_cash_cents',v_expected_cash,
  'counted_cash_cents',v_counted_after_payments,'difference_cents',v_difference,
  'expected_methods_total_cents',v_cash_sales+v_pix_sales+v_card_sales+v_other_sales);
end;
$function$;

revoke all on function public.close_cash_register_v2(uuid,bigint,text) from public,anon;
grant execute on function public.close_cash_register_v2(uuid,bigint,text) to authenticated;


-- Inclui eventuais outros métodos no total esperado da conferência.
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
 v_methods_expected:=coalesce(v_session.cash_sales_cents,0)+coalesce(v_session.pix_sales_cents,0)+coalesce(v_session.card_sales_cents,0)+coalesce(v_session.other_sales_cents,0);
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
grant execute on function public.close_cash_register_v2(uuid,bigint,bigint,bigint,text) to authenticated;

-- Mantém compras do caixa fora das vendas e compara o total informado com todas as vendas.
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
 v_counted_after_payments bigint:=0;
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
 if p_counted_cash_cents is null or p_counted_cash_cents<0
   or p_counted_cash_cents+p_cashbox_purchases_cents>1000000000 then
  raise exception 'Informe um valor válido para o dinheiro contado e as compras do caixa.';
 end if;

 -- Reconstitui o dinheiro antes da compra para a validação da rotina original.
 v_result:=public.close_cash_register_v2(
  p_session_id,p_counted_cash_cents+p_cashbox_purchases_cents,
  p_counted_pix_cents,p_counted_card_cents,p_closing_note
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

 -- A contagem física e o esperado são ambos reduzidos pela compra paga em espécie.
 v_expected_cash:=coalesce(v_session.expected_cash_cents,0)-p_cashbox_purchases_cents;
 v_counted_after_payments:=coalesce(v_session.counted_cash_cents,0)-p_cashbox_purchases_cents;
 v_difference:=v_counted_after_payments-v_expected_cash;

 -- Recompõe a compra somente na comparação dos recebimentos brutos de vendas.
 v_counted_cash_sales:=p_counted_cash_cents-coalesce(v_session.opening_cash_cents,0)
   +p_cashbox_purchases_cents;
 v_counted_methods_total:=v_counted_cash_sales+p_counted_pix_cents+p_counted_card_cents;
 v_methods_expected:=coalesce(v_session.cash_sales_cents,0)
   +coalesce(v_session.pix_sales_cents,0)+coalesce(v_session.card_sales_cents,0)
   +coalesce(v_session.other_sales_cents,0);
 v_methods_difference:=v_counted_methods_total-v_methods_expected;
 v_close_status:=case when v_difference=0 and v_methods_difference=0
   then 'CONFERIDO' else 'DIVERGENCIA' end;

 update public.cash_register_sessions
 set day_purchases_cents=p_day_purchases_cents,
     cashbox_purchases_cents=p_cashbox_purchases_cents,
     expected_cash_cents=v_expected_cash,
     counted_cash_cents=v_counted_after_payments,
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
   'counted_cash_after_staff_payments_and_purchases_cents',v_counted_after_payments,
   'difference_cents',v_difference,
   'counted_cash_received_adjusted_for_purchases_cents',v_counted_cash_sales,
   'staff_cash_payments_cents',v_staff_cash_payments));
 return v_result||jsonb_build_object(
  'day_purchases_cents',p_day_purchases_cents,
  'cashbox_purchases_cents',p_cashbox_purchases_cents,
  'expected_cash_cents',v_expected_cash,
  'counted_cash_cents',v_counted_after_payments,
  'difference_cents',v_difference,
  'methods_total_difference_cents',v_methods_difference,
  'close_status',v_close_status);
end; $$;
revoke all on function public.close_cash_register_with_purchases(uuid,bigint,bigint,bigint,text,bigint,bigint) from public,anon;
grant execute on function public.close_cash_register_with_purchases(uuid,bigint,bigint,bigint,text,bigint,bigint) to authenticated;

commit;
