begin;

alter table public.cash_register_sessions
  add column if not exists cash_left_for_next_day_cents bigint
  not null default 0
  check (cash_left_for_next_day_cents >= 0);

-- A conferência passa a comparar o total declarado pelo funcionário com o
-- total de vendas válido do sistema, sem usar payment_method dos pedidos
-- para decidir quanto deveria ter sido recebido em dinheiro/Pix/cartão.
drop function if exists public.close_cash_register_with_purchases(uuid,bigint,bigint,bigint,text,bigint,bigint);

create function public.close_cash_register_with_purchases(
 p_session_id uuid,
 p_counted_cash_cents bigint,
 p_counted_pix_cents bigint,
 p_counted_card_cents bigint,
 p_closing_note text default null,
 p_day_purchases_cents bigint default 0,
 p_cashbox_purchases_cents bigint default 0,
 p_cash_left_for_next_day_cents bigint default 0
) returns jsonb
language plpgsql
security definer
set search_path=public,private,pg_temp
as $$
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
   or p_cash_left_for_next_day_cents is null
   or least(p_day_purchases_cents,p_cashbox_purchases_cents,p_cash_left_for_next_day_cents)<0
   or greatest(p_day_purchases_cents,p_cashbox_purchases_cents,p_cash_left_for_next_day_cents)>1000000000 then
  raise exception 'Informe valores válidos para compras e valor deixado para o dia seguinte.';
 end if;
 if p_counted_cash_cents is null or p_counted_pix_cents is null or p_counted_card_cents is null
   or least(p_counted_cash_cents,p_counted_pix_cents,p_counted_card_cents)<0
   or greatest(p_counted_cash_cents,p_counted_pix_cents,p_counted_card_cents)>1000000000
   or p_counted_cash_cents+p_cashbox_purchases_cents>1000000000 then
  raise exception 'Informe valores válidos para Dinheiro, Pix e Cartão.';
 end if;

 -- A rotina base preserva autorização, trava da sessão e apuração do total
 -- de pedidos válidos. O ajuste abaixo substitui a conferência por método.
 v_result:=public.close_cash_register_v2(
   p_session_id,
   p_counted_cash_cents+p_cashbox_purchases_cents,
   p_counted_pix_cents,
   p_counted_card_cents,
   p_closing_note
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
 where cash_register_session_id=p_session_id
   and payment_method='CASH';

 v_counted_cash_sales:=p_counted_cash_cents
   -coalesce(v_session.opening_cash_cents,0)
   +p_cashbox_purchases_cents;
 v_counted_methods_total:=v_counted_cash_sales+p_counted_pix_cents+p_counted_card_cents;
 v_methods_expected:=coalesce(v_session.total_sales_cents,0);
 v_methods_difference:=v_counted_methods_total-v_methods_expected;

 -- Para o saldo físico esperado, o dinheiro é o total de vendas do sistema
 -- menos Pix e cartão declarados pelo funcionário, acrescido do fundo.
 v_expected_cash:=coalesce(v_session.opening_cash_cents,0)
   +greatest(v_methods_expected-p_counted_pix_cents-p_counted_card_cents,0)
   -p_cashbox_purchases_cents-v_staff_cash_payments;
 v_counted_after_payments:=p_counted_cash_cents-v_staff_cash_payments;
 v_difference:=v_counted_after_payments-v_expected_cash;
 v_close_status:=case when v_methods_difference=0 and v_difference=0
   then 'CONFERIDO' else 'DIVERGENCIA' end;

 update public.cash_register_sessions
 set day_purchases_cents=p_day_purchases_cents,
     cashbox_purchases_cents=p_cashbox_purchases_cents,
     cash_left_for_next_day_cents=p_cash_left_for_next_day_cents,
     expected_cash_cents=v_expected_cash,
     counted_cash_cents=v_counted_after_payments,
     difference_cents=v_difference,
     counted_cash_received_cents=v_counted_cash_sales,
     counted_pix_received_cents=p_counted_pix_cents,
     counted_card_received_cents=p_counted_card_cents,
     counted_methods_total_cents=v_counted_methods_total,
     methods_total_difference_cents=v_methods_difference,
     close_status=v_close_status
 where id=p_session_id;

 insert into public.audit_log(actor_user_id,action,entity_type,entity_id,details)
 values(auth.uid(),'CASH_REGISTER_DECLARED_METHODS_RECONCILED','cash_register',p_session_id,
  jsonb_build_object(
   'cash_left_for_next_day_cents',p_cash_left_for_next_day_cents,
   'counted_cash_physical_cents',p_counted_cash_cents,
   'opening_cash_cents',v_session.opening_cash_cents,
   'counted_cash_sales_cents',v_counted_cash_sales,
   'counted_pix_cents',p_counted_pix_cents,
   'counted_card_cents',p_counted_card_cents,
   'declared_methods_total_cents',v_counted_methods_total,
   'system_sales_total_cents',v_methods_expected,
   'methods_difference_cents',v_methods_difference,
   'expected_cash_after_staff_payments_cents',v_expected_cash,
   'counted_cash_after_staff_payments_cents',v_counted_after_payments,
   'cash_difference_cents',v_difference,
   'day_purchases_cents',p_day_purchases_cents,
   'cashbox_purchases_cents',p_cashbox_purchases_cents
  ));

 return v_result||jsonb_build_object(
  'cash_left_for_next_day_cents',p_cash_left_for_next_day_cents,
  'counted_cash_received_cents',v_counted_cash_sales,
  'counted_pix_received_cents',p_counted_pix_cents,
  'counted_card_received_cents',p_counted_card_cents,
  'counted_methods_total_cents',v_counted_methods_total,
  'expected_methods_total_cents',v_methods_expected,
  'methods_total_difference_cents',v_methods_difference,
  'expected_cash_cents',v_expected_cash,
  'counted_cash_cents',v_counted_after_payments,
  'difference_cents',v_difference,
  'close_status',v_close_status
 );
end;
$$;

revoke all on function public.close_cash_register_with_purchases(uuid,bigint,bigint,bigint,text,bigint,bigint,bigint) from public,anon;
grant execute on function public.close_cash_register_with_purchases(uuid,bigint,bigint,bigint,text,bigint,bigint,bigint) to authenticated;

commit;
