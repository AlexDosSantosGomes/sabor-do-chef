begin;

create or replace function public.get_daily_management_report(p_report_date date)
returns jsonb
language plpgsql
security definer
set search_path to 'public', 'private', 'pg_temp'
as $function$
declare
  v_start timestamptz := p_report_date::timestamp at time zone 'America/Sao_Paulo';
  v_end timestamptz := (p_report_date+1)::timestamp at time zone 'America/Sao_Paulo';
  v_cash bigint:=0; v_pix bigint:=0; v_card bigint:=0; v_total bigint:=0; v_sales_total bigint:=0; v_other bigint:=0;
  v_staff_cash bigint:=0; v_staff_pix bigint:=0;
  v_products jsonb; v_ranking jsonb; v_stock jsonb; v_payments jsonb; v_sessions jsonb; v_fiado_by_company jsonb;
  v_opening_cash bigint:=0; v_cashbox_purchases bigint:=0;
  v_fiado_total bigint:=0; v_fiado_orders integer:=0; v_fiado_meals integer:=0;
begin
  if auth.uid() is null or not private.is_active_admin() then
    raise exception 'Relatório restrito ao administrador.';
  end if;
  if p_report_date is null or p_report_date < date '2020-01-01'
     or p_report_date > (now() at time zone 'America/Sao_Paulo')::date then
    raise exception 'Selecione uma data válida.';
  end if;

  -- Salão usa o momento do pagamento. Delivery e retirada usam paid_at quando
  -- disponível; no fluxo atual, pedidos entregues/retirados não preenchem paid_at,
  -- então created_at é a referência disponível. Apenas pedidos ENTREGUE entram.
  select
    coalesce(sum(o.total_cents) filter(where upper(coalesce(o.paid_payment_method,o.payment_method,'')) in ('CASH','DINHEIRO')),0)::bigint,
    coalesce(sum(o.total_cents) filter(where upper(coalesce(o.paid_payment_method,o.payment_method,''))='PIX'),0)::bigint,
    coalesce(sum(o.total_cents) filter(where upper(coalesce(o.paid_payment_method,o.payment_method,'')) in ('CARD','CARTAO','CARTÃO')),0)::bigint,
    coalesce(sum(o.total_cents),0)::bigint
  into v_cash,v_pix,v_card,v_sales_total
  from public.orders o
  where o.status<>'CANCELADO'::public.order_status
    and coalesce(o.is_fiado,false)=false
    and (
      (o.order_type='SALAO'::public.order_type and o.paid_at>=v_start and o.paid_at<v_end)
      or
      (o.order_type in ('DELIVERY'::public.order_type,'PICKUP'::public.order_type)
        and o.status='ENTREGUE'::public.order_status
        and coalesce(o.paid_at,o.created_at)>=v_start
        and coalesce(o.paid_at,o.created_at)<v_end)
    );

  -- Convênios são recebimentos de dívidas anteriores, não vendas do dia.
  -- O total do sistema vem exclusivamente dos pedidos válidos não fiados.
  v_total:=v_sales_total;
  v_other:=greatest(v_total-v_cash-v_pix-v_card,0);

  select count(*)::integer,
    coalesce(sum(coalesce(o.fiado_total_cents,o.total_cents)),0)::bigint,
    coalesce(sum(coalesce(o.fiado_meal_quantity,0)),0)::integer
  into v_fiado_orders,v_fiado_total,v_fiado_meals
  from public.orders o
  where coalesce(o.is_fiado,false)=true
    and o.status<>'CANCELADO'::public.order_status
    and coalesce(o.fiado_at,o.created_at)>=v_start
    and coalesce(o.fiado_at,o.created_at)<v_end;

  select coalesce(jsonb_agg(jsonb_build_object(
    'company_name',x.company_name,'order_count',x.order_count,
    'meal_quantity',x.meal_quantity,'total_cents',x.total_cents
  ) order by x.company_name),'[]'::jsonb)
  into v_fiado_by_company
  from (
    select coalesce(nullif(btrim(o.fiado_company_name),''),'Sem empresa informada') as company_name,
      count(*)::integer as order_count,
      coalesce(sum(coalesce(o.fiado_meal_quantity,0)),0)::integer as meal_quantity,
      coalesce(sum(coalesce(o.fiado_total_cents,o.total_cents)),0)::bigint as total_cents
    from public.orders o
    where coalesce(o.is_fiado,false)=true
      and o.status<>'CANCELADO'::public.order_status
      and coalesce(o.fiado_at,o.created_at)>=v_start
      and coalesce(o.fiado_at,o.created_at)<v_end
    group by coalesce(nullif(btrim(o.fiado_company_name),''),'Sem empresa informada')
  ) x;

  select
    coalesce(sum(amount_cents) filter(where payment_method='CASH'),0)::bigint,
    coalesce(sum(amount_cents) filter(where payment_method='PIX'),0)::bigint
  into v_staff_cash,v_staff_pix
  from public.staff_daily_payments p
  where p.paid_at>=v_start and p.paid_at<v_end;

  select coalesce(jsonb_agg(jsonb_build_object('product_name',x.product_name,'category_name',x.category_name,'quantity',x.quantity,'sales_cents',x.sales_cents) order by x.product_name),'[]'::jsonb)
  into v_products
  from (
    select oi.product_name_snapshot as product_name,coalesce(c.name,'Sem categoria') as category_name,
      sum(oi.quantity)::integer as quantity,sum(oi.quantity*oi.unit_price_cents)::bigint as sales_cents
    from public.order_items oi
    join public.orders o on o.id=oi.order_id
    left join public.products p on p.id=oi.product_id
    left join public.categories c on c.id=p.category_id
    where o.status<>'CANCELADO'::public.order_status
      and coalesce(o.is_fiado,false)=false
      and (
        (o.order_type='SALAO'::public.order_type and o.paid_at>=v_start and o.paid_at<v_end)
        or
        (o.order_type in ('DELIVERY'::public.order_type,'PICKUP'::public.order_type)
          and o.status='ENTREGUE'::public.order_status
          and coalesce(o.paid_at,o.created_at)>=v_start
          and coalesce(o.paid_at,o.created_at)<v_end)
      )
    group by oi.product_name_snapshot,coalesce(c.name,'Sem categoria')
  ) x;

  select coalesce(jsonb_agg(jsonb_build_object('product_name',x.product_name,'quantity',x.quantity) order by x.quantity desc,x.product_name),'[]'::jsonb)
  into v_ranking
  from (
    select oi.product_name_snapshot as product_name,sum(oi.quantity)::integer as quantity
    from public.order_items oi
    join public.orders o on o.id=oi.order_id
    left join public.products p on p.id=oi.product_id
    left join public.categories c on c.id=p.category_id
    where o.status<>'CANCELADO'::public.order_status
      and coalesce(o.is_fiado,false)=false
      and (
        (o.order_type='SALAO'::public.order_type and o.paid_at>=v_start and o.paid_at<v_end)
        or
        (o.order_type in ('DELIVERY'::public.order_type,'PICKUP'::public.order_type)
          and o.status='ENTREGUE'::public.order_status
          and coalesce(o.paid_at,o.created_at)>=v_start
          and coalesce(o.paid_at,o.created_at)<v_end)
      )
      and lower(coalesce(c.name,'')) not in ('bebidas','sobremesas')
    group by oi.product_name_snapshot
  ) x;

  select coalesce(jsonb_agg(jsonb_build_object('product_name',p.name,'category_name',c.name,'stock_quantity',p.stock_quantity) order by c.name,p.name),'[]'::jsonb)
  into v_stock
  from public.products p
  join public.categories c on c.id=p.category_id
  where lower(c.name) in ('bebidas','sobremesas');

  select coalesce(jsonb_agg(jsonb_build_object('staff_name',s.full_name,'job_title',s.job_title,
    'amount_cents',p.amount_cents,'payment_method',p.payment_method,'paid_at',p.paid_at,
    'session_id',p.cash_register_session_id) order by p.paid_at,s.full_name),'[]'::jsonb)
  into v_payments
  from public.staff_daily_payments p
  join public.payroll_staff s on s.id=p.staff_id
  where p.paid_at>=v_start and p.paid_at<v_end;

  select coalesce(sum(opening_cash_cents),0)::bigint
  into v_opening_cash
  from public.cash_register_sessions
  where opened_at>=v_start and opened_at<v_end;

  select coalesce(sum(cashbox_purchases_cents),0)::bigint
  into v_cashbox_purchases
  from public.cash_register_sessions
  where opened_at>=v_start and opened_at<v_end;

  select coalesce(jsonb_agg(jsonb_build_object('id',s.id,'role',s.role,'opened_at',s.opened_at,'closed_at',s.closed_at,
    'opening_cash_cents',s.opening_cash_cents,'cash_sales_cents',s.cash_sales_cents,
    'pix_sales_cents',s.pix_sales_cents,'card_sales_cents',s.card_sales_cents,
    'company_cash_received_cents',s.company_cash_received_cents,'company_pix_received_cents',s.company_pix_received_cents,
    'company_card_received_cents',s.company_card_received_cents,'expected_cash_cents',s.expected_cash_cents,
    'counted_cash_cents',s.counted_cash_cents,'difference_cents',s.difference_cents,'close_status',s.close_status,
    'counted_cash_received_cents',s.counted_cash_received_cents,
    'counted_pix_received_cents',s.counted_pix_received_cents,
    'counted_card_received_cents',s.counted_card_received_cents,
    'counted_methods_total_cents',s.counted_methods_total_cents,
    'methods_total_difference_cents',s.methods_total_difference_cents,
    'day_purchases_cents',s.day_purchases_cents,'cashbox_purchases_cents',s.cashbox_purchases_cents,
    'opened_by',coalesce(nullif(u.raw_user_meta_data->>'display_name',''),u.email,s.user_id::text))
    order by s.opened_at),'[]'::jsonb)
  into v_sessions
  from public.cash_register_sessions s
  left join auth.users u on u.id=s.user_id
  where s.opened_at>=v_start and s.opened_at<v_end;

  return jsonb_build_object(
    'report_date',p_report_date,
    'cash_entries_cents',v_cash,'pix_entries_cents',v_pix,'card_entries_cents',v_card,
    'other_entries_cents',v_other,'pix_card_entries_cents',v_pix+v_card,
    'total_entries_cents',v_total,'total_sales_cents',v_total,
    'fiado_sales_cents',v_fiado_total,'fiado_order_count',v_fiado_orders,
    'fiado_meal_quantity',v_fiado_meals,'fiado_by_company',v_fiado_by_company,
    'staff_cash_payments_cents',v_staff_cash,'staff_pix_payments_cents',v_staff_pix,
    'staff_total_payments_cents',v_staff_cash+v_staff_pix,
    'cash_balance_cents',v_opening_cash+v_cash-v_staff_cash-v_cashbox_purchases,
    'pix_balance_cents',v_pix-v_staff_pix,'card_receivable_cents',v_card,
    'products',v_products,'ranking',v_ranking,'stock',v_stock,
    'staff_payments',v_payments,'cash_sessions',v_sessions
  );
end;
$function$;

revoke all on function public.get_daily_management_report(date) from public,anon;
grant execute on function public.get_daily_management_report(date) to authenticated;

-- Retorna também o total do sistema e o total declarado para exibição no fechamento.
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
  'expected_methods_total_cents',v_methods_expected,
  'counted_methods_total_cents',v_counted_methods_total,
  'close_status',v_close_status);
end; $$;

revoke all on function public.close_cash_register_with_purchases(uuid,bigint,bigint,bigint,text,bigint,bigint) from public,anon;
grant execute on function public.close_cash_register_with_purchases(uuid,bigint,bigint,bigint,text,bigint,bigint) to authenticated;
commit;
