-- Conferência separada por forma de recebimento no fechamento.
begin;
alter table public.cash_register_sessions
  add column if not exists counted_cash_received_cents bigint,
  add column if not exists counted_pix_received_cents bigint,
  add column if not exists counted_card_received_cents bigint,
  add column if not exists counted_methods_total_cents bigint,
  add column if not exists methods_total_difference_cents bigint;

create or replace function public.close_cash_register_v2(
  p_session_id uuid,
  p_counted_cash_cents bigint,
  p_counted_pix_cents bigint,
  p_counted_card_cents bigint,
  p_closing_note text default null
) returns jsonb
language plpgsql security definer
set search_path = public, private, pg_temp
as $$
declare
  v_session public.cash_register_sessions%rowtype;
  v_sales bigint:=0;
  v_total_counted bigint:=0;
  v_cash_payments bigint:=0;
  v_pix_payments bigint:=0;
  v_expected_cash bigint:=0;
  v_cash_difference bigint:=0;
  v_methods_difference bigint:=0;
  v_result jsonb;
begin
  if auth.uid() is null then raise exception 'Entre com sua conta antes de fechar o caixa.'; end if;
  if p_counted_cash_cents is null or p_counted_pix_cents is null or p_counted_card_cents is null
     or least(p_counted_cash_cents,p_counted_pix_cents,p_counted_card_cents)<0
     or greatest(p_counted_cash_cents,p_counted_pix_cents,p_counted_card_cents)>1000000000 then
    raise exception 'Informe valores válidos para Dinheiro, Pix e Cartão.';
  end if;
  if length(coalesce(p_closing_note,''))>300 then raise exception 'A observação deve ter até 300 caracteres.'; end if;
  select * into v_session from public.cash_register_sessions where id=p_session_id for update;
  if not found then raise exception 'Abertura de caixa não encontrada.'; end if;
  if v_session.closed_at is not null then
    return jsonb_build_object('id',v_session.id,'already_closed',true,'close_status',v_session.close_status,
      'expected_cash_cents',v_session.expected_cash_cents,'counted_cash_cents',v_session.counted_cash_cents,
      'difference_cents',v_session.difference_cents,
      'counted_methods_total_cents',v_session.counted_methods_total_cents,
      'methods_total_difference_cents',v_session.methods_total_difference_cents);
  end if;
  if v_session.user_id<>auth.uid() and not private.is_active_admin() then raise exception 'Você só pode fechar o caixa do seu próprio login.'; end if;

  select coalesce(sum(o.total_cents),0)::bigint into v_sales
  from public.orders o
  where o.status<>'CANCELADO'::public.order_status and coalesce(o.is_fiado,false)=false
    and o.paid_at>=v_session.opened_at and o.paid_at<=now()
    and ((o.order_type='SALAO'::public.order_type and o.paid_by=v_session.user_id)
      or o.order_type in ('DELIVERY'::public.order_type,'PICKUP'::public.order_type));

  v_total_counted:=p_counted_cash_cents+p_counted_pix_cents+p_counted_card_cents;
  -- A função legada grava os totais e encerra a sessão; passamos a soma conferida,
  -- sem substituir os três valores individuais informados pelo funcionário.
  v_result:=public.close_cash_register(p_session_id,v_total_counted,p_closing_note);
  if coalesce((v_result->>'already_closed')::boolean,false) then return v_result; end if;

  select * into v_session from public.cash_register_sessions where id=p_session_id;
  select coalesce(sum(amount_cents) filter(where payment_method='CASH'),0)::bigint,
         coalesce(sum(amount_cents) filter(where payment_method='PIX'),0)::bigint
    into v_cash_payments,v_pix_payments
  from public.staff_daily_payments where cash_register_session_id=p_session_id;

  v_expected_cash:=v_session.opening_cash_cents+coalesce(v_session.cash_sales_cents,0)
    +coalesce(v_session.company_cash_received_cents,0)-v_cash_payments;
  v_cash_difference:=p_counted_cash_cents-v_expected_cash;
  v_methods_difference:=v_total_counted-v_sales;

  update public.cash_register_sessions
  set counted_cash_cents=p_counted_cash_cents,
      counted_cash_received_cents=p_counted_cash_cents,
      counted_pix_received_cents=p_counted_pix_cents,
      counted_card_received_cents=p_counted_card_cents,
      counted_methods_total_cents=v_total_counted,
      methods_total_difference_cents=v_methods_difference,
      expected_cash_cents=v_expected_cash,difference_cents=v_cash_difference,
      close_status=case when v_cash_difference=0 and v_methods_difference=0 then 'CONFERIDO' else 'DIVERGENCIA' end
  where id=p_session_id;

  insert into public.audit_log(actor_user_id,action,entity_type,entity_id,details)
  values(auth.uid(),'CASH_REGISTER_METHODS_RECONCILED','cash_register',p_session_id,
    jsonb_build_object('counted_cash_cents',p_counted_cash_cents,'counted_pix_cents',p_counted_pix_cents,
      'counted_card_cents',p_counted_card_cents,'counted_methods_total_cents',v_total_counted,
      'expected_sales_cents',v_sales,'methods_total_difference_cents',v_methods_difference,
      'expected_cash_cents',v_expected_cash,'cash_difference_cents',v_cash_difference,
      'staff_cash_payments_cents',v_cash_payments,'staff_pix_payments_cents',v_pix_payments));

  return v_result || jsonb_build_object('expected_cash_cents',v_expected_cash,
    'counted_cash_cents',p_counted_cash_cents,'difference_cents',v_cash_difference,
    'counted_pix_cents',p_counted_pix_cents,'counted_card_cents',p_counted_card_cents,
    'counted_methods_total_cents',v_total_counted,'expected_sales_cents',v_sales,
    'methods_total_difference_cents',v_methods_difference,
    'close_status',case when v_cash_difference=0 and v_methods_difference=0 then 'CONFERIDO' else 'DIVERGENCIA' end);
end;
$$;
revoke all on function public.close_cash_register_v2(uuid,bigint,bigint,bigint,text) from public,anon;
grant execute on function public.close_cash_register_v2(uuid,bigint,bigint,bigint,text) to authenticated;
commit;
