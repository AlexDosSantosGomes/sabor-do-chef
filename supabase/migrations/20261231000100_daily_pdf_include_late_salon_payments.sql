begin;

-- O salão pertence à data do pedido, mesmo quando o pagamento é confirmado após o fechamento do caixa.
-- Só entram pedidos efetivamente pagos; a forma de pagamento vem do registro confirmado.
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

  -- Salão é atribuído à data do pedido, mesmo se o pagamento for confirmado após o fechamento.
  -- Só entram pedidos com pagamento confirmado. Delivery e retirada usam paid_at quando
  -- disponível; no fluxo atual, pedidos entregues/retirados não preenchem paid_at.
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
      (o.order_type='SALAO'::public.order_type and o.payment_status='PAGO' and o.created_at>=v_start and o.created_at<v_end)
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
        (o.order_type='SALAO'::public.order_type and o.payment_status='PAGO' and o.created_at>=v_start and o.created_at<v_end)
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
        (o.order_type='SALAO'::public.order_type and o.payment_status='PAGO' and o.created_at>=v_start and o.created_at<v_end)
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

commit;
