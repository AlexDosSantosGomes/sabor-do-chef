-- Permite registrar compras pagas com o caixa mesmo quando reduzem o dinheiro abaixo do fundo inicial.
-- A rotina base recebe o valor reconstituído antes da compra para preservar sua validação;
-- em seguida, o fechamento grava a contagem física e o esperado líquidos da compra.
begin;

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
   +coalesce(v_session.pix_sales_cents,0)+coalesce(v_session.card_sales_cents,0);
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