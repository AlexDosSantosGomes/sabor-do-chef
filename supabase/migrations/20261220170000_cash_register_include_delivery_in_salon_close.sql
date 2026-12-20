-- Inclui todas as vendas de delivery e retirada no caixa do salão,
-- pois o funcionário do salão é quem recebe e confere esses pagamentos.
-- As vendas SALAO continuam vinculadas ao login que recebeu o pagamento.
begin;

create or replace function public.close_cash_register(
  p_session_id uuid,
  p_counted_total_received_cents bigint,
  p_closing_note text default null
)
returns jsonb
language plpgsql
security definer
set search_path = public, private, pg_temp
as $function$
declare
  v_session public.cash_register_sessions%rowtype;
  v_closed_at timestamptz := now();
  v_cash bigint := 0;
  v_pix bigint := 0;
  v_card bigint := 0;
  v_other bigint := 0;
  v_company_cash bigint := 0;
  v_company_pix bigint := 0;
  v_company_card bigint := 0;
  v_total bigint := 0;
  v_count integer := 0;
  v_expected bigint := 0;
  v_difference bigint := 0;
  v_status text;
  v_salon bigint := 0;
  v_delivery bigint := 0;
  v_pickup bigint := 0;
  v_salon_count integer := 0;
  v_delivery_count integer := 0;
  v_pickup_count integer := 0;
begin
  if auth.uid() is null then raise exception 'Entre com sua conta antes de fechar o caixa.'; end if;
  if p_counted_total_received_cents is null or p_counted_total_received_cents < 0 or p_counted_total_received_cents > 1000000000 then
    raise exception 'Informe o total efetivamente recebido em Dinheiro, Pix e Cartão.';
  end if;
  if length(coalesce(p_closing_note, '')) > 300 then raise exception 'A observação deve ter até 300 caracteres.'; end if;
  if not private.is_active_admin() and not private.has_staff_role('SALON') then
    raise exception 'O fechamento de caixa está disponível apenas para o administrador e funcionários do salão.';
  end if;

  select * into v_session from public.cash_register_sessions where id=p_session_id for update;
  if not found then raise exception 'Abertura de caixa não encontrada.'; end if;
  if v_session.role not in ('ADMIN','SALON') then raise exception 'Este caixa não pertence a uma operação autorizada.'; end if;
  if v_session.user_id<>auth.uid() and not private.is_active_admin() then
    raise exception 'Você só pode fechar o caixa do seu próprio login.';
  end if;

  if v_session.closed_at is not null then
    return jsonb_build_object(
      'id',v_session.id,'already_closed',true,'opening_cash_cents',v_session.opening_cash_cents,
      'cash_sales_cents',v_session.cash_sales_cents,'pix_sales_cents',v_session.pix_sales_cents,
      'card_sales_cents',v_session.card_sales_cents,'total_sales_cents',v_session.total_sales_cents,
      'company_cash_received_cents',v_session.company_cash_received_cents,
      'company_pix_received_cents',v_session.company_pix_received_cents,
      'company_card_received_cents',v_session.company_card_received_cents,
      'expected_total_received_cents',v_session.expected_total_received_cents,
      'counted_total_received_cents',v_session.counted_total_received_cents,
      'total_received_difference_cents',v_session.total_received_difference_cents,
      'close_status',v_session.close_status,'closed_at',v_session.closed_at
    );
  end if;

  -- Salão: vendas recebidas pelo próprio funcionário.
  -- Delivery/retirada: todas as vendas pagas no período do caixa do salão,
  -- independentemente do login que marcou o pedido como entregue.
  select
    coalesce(sum(o.total_cents) filter(where upper(coalesce(o.paid_payment_method,o.payment_method,'')) in ('CASH','DINHEIRO')),0)::bigint,
    coalesce(sum(o.total_cents) filter(where upper(coalesce(o.paid_payment_method,o.payment_method,''))='PIX'),0)::bigint,
    coalesce(sum(o.total_cents) filter(where upper(coalesce(o.paid_payment_method,o.payment_method,'')) in ('CARD','CARTAO','CARTÃO')),0)::bigint,
    coalesce(sum(o.total_cents) filter(where upper(coalesce(o.paid_payment_method,o.payment_method,'')) not in ('CASH','DINHEIRO','PIX','CARD','CARTAO','CARTÃO')),0)::bigint,
    count(*)::integer,
    coalesce(sum(o.total_cents) filter(where o.order_type='SALAO'::public.order_type),0)::bigint,
    coalesce(sum(o.total_cents) filter(where o.order_type='DELIVERY'::public.order_type),0)::bigint,
    coalesce(sum(o.total_cents) filter(where o.order_type='PICKUP'::public.order_type),0)::bigint,
    count(*) filter(where o.order_type='SALAO'::public.order_type)::integer,
    count(*) filter(where o.order_type='DELIVERY'::public.order_type)::integer,
    count(*) filter(where o.order_type='PICKUP'::public.order_type)::integer
  into v_cash,v_pix,v_card,v_other,v_count,
       v_salon,v_delivery,v_pickup,v_salon_count,v_delivery_count,v_pickup_count
  from public.orders o
  where o.paid_at>=v_session.opened_at and o.paid_at<=v_closed_at
    and o.status<>'CANCELADO'::public.order_status
    and coalesce(o.is_fiado,false)=false
    and (
      (o.order_type='SALAO'::public.order_type and o.paid_by=v_session.user_id)
      or o.order_type in ('DELIVERY'::public.order_type,'PICKUP'::public.order_type)
    );

  select
    coalesce(sum(amount_cents) filter(where payment_method='CASH'),0)::bigint,
    coalesce(sum(amount_cents) filter(where payment_method='PIX'),0)::bigint,
    coalesce(sum(amount_cents) filter(where payment_method='CARD'),0)::bigint
  into v_company_cash,v_company_pix,v_company_card
  from public.company_payments
  where received_by=v_session.user_id and received_at>=v_session.opened_at and received_at<=v_closed_at;

  v_total:=v_cash+v_pix+v_card+v_other;
  v_expected:=v_total;
  v_difference:=p_counted_total_received_cents-v_expected;
  v_status:=case when v_difference=0 then 'CONFERIDO' else 'DIVERGENCIA' end;

  update public.cash_register_sessions
  set closed_at=v_closed_at,closed_by=auth.uid(),cash_sales_cents=v_cash,pix_sales_cents=v_pix,
      card_sales_cents=v_card,other_sales_cents=v_other,total_sales_cents=v_total,paid_order_count=v_count,
      company_cash_received_cents=v_company_cash,company_pix_received_cents=v_company_pix,
      company_card_received_cents=v_company_card,expected_total_received_cents=v_expected,
      counted_total_received_cents=p_counted_total_received_cents,total_received_difference_cents=v_difference,close_status=v_status,
      closing_note=nullif(trim(coalesce(p_closing_note,'')),'')
  where id=v_session.id;

  insert into public.audit_log(actor_user_id,action,entity_type,entity_id,details)
  values(auth.uid(),'CASH_REGISTER_CLOSED','cash_register',v_session.id,jsonb_build_object(
    'role',v_session.role,'opened_at',v_session.opened_at,'closed_at',v_closed_at,
    'opening_cash_cents',v_session.opening_cash_cents,'cash_sales_cents',v_cash,'pix_sales_cents',v_pix,
    'card_sales_cents',v_card,'other_sales_cents',v_other,'total_sales_cents',v_total,
    'salon_sales_cents',v_salon,'delivery_sales_cents',v_delivery,'pickup_sales_cents',v_pickup,
    'salon_order_count',v_salon_count,'delivery_order_count',v_delivery_count,'pickup_order_count',v_pickup_count,
    'company_cash_received_cents',v_company_cash,'company_pix_received_cents',v_company_pix,
    'company_card_received_cents',v_company_card,'paid_order_count',v_count,
    'expected_total_received_cents',v_expected,'counted_total_received_cents',p_counted_total_received_cents,
    'total_received_difference_cents',v_difference,'close_status',v_status,
    'closing_note',nullif(trim(coalesce(p_closing_note,'')), '')
  ));

  return jsonb_build_object(
    'id',v_session.id,'opened_at',v_session.opened_at,'closed_at',v_closed_at,
    'opening_cash_cents',v_session.opening_cash_cents,'cash_sales_cents',v_cash,'pix_sales_cents',v_pix,
    'card_sales_cents',v_card,'other_sales_cents',v_other,'total_sales_cents',v_total,
    'salon_sales_cents',v_salon,'delivery_sales_cents',v_delivery,'pickup_sales_cents',v_pickup,
    'salon_order_count',v_salon_count,'delivery_order_count',v_delivery_count,'pickup_order_count',v_pickup_count,
    'company_cash_received_cents',v_company_cash,'company_pix_received_cents',v_company_pix,
    'company_card_received_cents',v_company_card,'paid_order_count',v_count,
    'expected_total_received_cents',v_expected,'counted_total_received_cents',p_counted_total_received_cents,
    'total_received_difference_cents',v_difference,'close_status',v_status
  );
end;
$function$;

revoke all on function public.close_cash_register(uuid,bigint,text) from public,anon;
grant execute on function public.close_cash_register(uuid,bigint,text) to authenticated;

commit;
