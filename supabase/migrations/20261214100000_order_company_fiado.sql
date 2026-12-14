begin;

alter table public.orders
  add column if not exists is_fiado boolean not null default false,
  add column if not exists fiado_company_id uuid references public.company_accounts(id),
  add column if not exists fiado_employee_id uuid references public.company_employees(id),
  add column if not exists fiado_company_name text,
  add column if not exists fiado_employee_name text,
  add column if not exists fiado_meal_quantity integer,
  add column if not exists fiado_total_cents integer,
  add column if not exists fiado_at timestamptz;

alter table public.company_consumptions
  add column if not exists order_id uuid references public.orders(id);

create unique index if not exists company_consumptions_order_id_uidx
  on public.company_consumptions(order_id) where order_id is not null;

create or replace function public.mark_order_as_company_fiado(
  p_order_id uuid,
  p_company_id uuid,
  p_employee_id uuid
)
returns jsonb
language plpgsql
security definer
set search_path = public, private, pg_temp
as $$
declare
  v_order public.orders%rowtype;
  v_company public.company_accounts%rowtype;
  v_employee public.company_employees%rowtype;
  v_meals integer := 0;
  v_total integer := 0;
  v_consumption_id uuid;
begin
  if auth.uid() is null or not private.is_active_admin() then
    raise exception 'Somente o administrador pode lançar um pedido no FIADO.';
  end if;

  select * into v_order from public.orders where id=p_order_id for update;
  if not found then raise exception 'Pedido não encontrado.'; end if;
  if v_order.order_type not in ('DELIVERY'::public.order_type,'PICKUP'::public.order_type) then
    raise exception 'Somente pedidos feitos pelo cardápio de entrega ou retirada podem ser lançados no FIADO.';
  end if;
  if v_order.status='CANCELADO'::public.order_status then
    raise exception 'Não é possível lançar um pedido cancelado no FIADO.';
  end if;
  if v_order.is_fiado then raise exception 'Este pedido já foi lançado no FIADO.'; end if;

  select * into v_company from public.company_accounts
   where id=p_company_id and is_active=true;
  if not found then raise exception 'Empresa não encontrada ou inativa.'; end if;

  select * into v_employee from public.company_employees
   where id=p_employee_id and company_id=p_company_id and is_active=true;
  if not found then raise exception 'Funcionário não encontrado ou inativo para esta empresa.'; end if;

  select coalesce(sum(oi.quantity),0)::integer into v_meals
    from public.order_items oi
    join public.products p on p.id=oi.product_id
    join public.categories c on c.id=p.category_id
   where oi.order_id=p_order_id and lower(c.name)='quentinha';

  if v_meals < 1 then raise exception 'O pedido não contém refeições da categoria Quentinha.'; end if;
  if v_meals > 50 then raise exception 'A quantidade de refeições excede o limite permitido.'; end if;
  v_total := v_meals * 1500;

  insert into public.company_consumptions(
    company_id,employee_id,quantity,unit_price_cents,total_cents,notes,created_by,order_id
  ) values (
    p_company_id,p_employee_id,v_meals,1500,v_total,
    'Pedido do site #'||v_order.order_number||' · FIADO',auth.uid(),p_order_id
  ) returning id into v_consumption_id;

  update public.orders set
    is_fiado=true,fiado_company_id=p_company_id,fiado_employee_id=p_employee_id,
    fiado_company_name=v_company.name,fiado_employee_name=v_employee.name,
    fiado_meal_quantity=v_meals,fiado_total_cents=v_total,fiado_at=now()
  where id=p_order_id;

  insert into public.audit_log(actor_user_id,action,entity_type,entity_id,details)
  values(auth.uid(),'ORDER_MARKED_COMPANY_FIADO','order',p_order_id,
    jsonb_build_object('order_number',v_order.order_number,'company_id',p_company_id,
      'company_name',v_company.name,'employee_id',p_employee_id,'employee_name',v_employee.name,
      'meal_quantity',v_meals,'unit_price_cents',1500,'total_cents',v_total,
      'company_consumption_id',v_consumption_id));

  return jsonb_build_object('order_id',p_order_id,'company_consumption_id',v_consumption_id,
    'meal_quantity',v_meals,'unit_price_cents',1500,'total_cents',v_total,
    'company_name',v_company.name,'employee_name',v_employee.name);
end;
$$;
revoke all on function public.mark_order_as_company_fiado(uuid,uuid,uuid) from public,anon;
grant execute on function public.mark_order_as_company_fiado(uuid,uuid,uuid) to authenticated;

create or replace function public.close_cash_register(
  p_session_id uuid,
  p_counted_cash_cents bigint,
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
begin
  if auth.uid() is null then raise exception 'Entre com sua conta antes de fechar o caixa.'; end if;
  if p_counted_cash_cents is null or p_counted_cash_cents < 0 or p_counted_cash_cents > 1000000000 then
    raise exception 'Informe o dinheiro contado no caixa.';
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
      'expected_cash_cents',v_session.expected_cash_cents,'counted_cash_cents',v_session.counted_cash_cents,
      'difference_cents',v_session.difference_cents,'close_status',v_session.close_status,'closed_at',v_session.closed_at
    );
  end if;

  select
    coalesce(sum(o.total_cents) filter(where upper(coalesce(o.paid_payment_method,o.payment_method,'')) in ('CASH','DINHEIRO')),0)::bigint,
    coalesce(sum(o.total_cents) filter(where upper(coalesce(o.paid_payment_method,o.payment_method,''))='PIX'),0)::bigint,
    coalesce(sum(o.total_cents) filter(where upper(coalesce(o.paid_payment_method,o.payment_method,'')) in ('CARD','CARTAO','CARTÃO')),0)::bigint,
    coalesce(sum(o.total_cents) filter(where upper(coalesce(o.paid_payment_method,o.payment_method,'')) not in ('CASH','DINHEIRO','PIX','CARD','CARTAO','CARTÃO')),0)::bigint,
    count(*)::integer
  into v_cash,v_pix,v_card,v_other,v_count
  from public.orders o
  where o.paid_by=v_session.user_id and o.paid_at>=v_session.opened_at and o.paid_at<=v_closed_at
    and o.status<>'CANCELADO'::public.order_status
    and coalesce(o.is_fiado,false)=false;

  select
    coalesce(sum(amount_cents) filter(where payment_method='CASH'),0)::bigint,
    coalesce(sum(amount_cents) filter(where payment_method='PIX'),0)::bigint,
    coalesce(sum(amount_cents) filter(where payment_method='CARD'),0)::bigint
  into v_company_cash,v_company_pix,v_company_card
  from public.company_payments
  where received_by=v_session.user_id and received_at>=v_session.opened_at and received_at<=v_closed_at;

  v_total:=v_cash+v_pix+v_card+v_other;
  v_expected:=v_session.opening_cash_cents+v_cash+v_company_cash;
  v_difference:=p_counted_cash_cents-v_expected;
  v_status:=case when v_difference=0 then 'CONFERIDO' else 'DIVERGENCIA' end;

  update public.cash_register_sessions
  set closed_at=v_closed_at,closed_by=auth.uid(),cash_sales_cents=v_cash,pix_sales_cents=v_pix,
      card_sales_cents=v_card,other_sales_cents=v_other,total_sales_cents=v_total,paid_order_count=v_count,
      company_cash_received_cents=v_company_cash,company_pix_received_cents=v_company_pix,
      company_card_received_cents=v_company_card,expected_cash_cents=v_expected,
      counted_cash_cents=p_counted_cash_cents,difference_cents=v_difference,close_status=v_status,
      closing_note=nullif(trim(coalesce(p_closing_note,'')),'')
  where id=v_session.id;

  insert into public.audit_log(actor_user_id,action,entity_type,entity_id,details)
  values(auth.uid(),'CASH_REGISTER_CLOSED','cash_register',v_session.id,jsonb_build_object(
    'role',v_session.role,'opened_at',v_session.opened_at,'closed_at',v_closed_at,
    'opening_cash_cents',v_session.opening_cash_cents,'cash_sales_cents',v_cash,'pix_sales_cents',v_pix,
    'card_sales_cents',v_card,'other_sales_cents',v_other,'total_sales_cents',v_total,
    'company_cash_received_cents',v_company_cash,'company_pix_received_cents',v_company_pix,
    'company_card_received_cents',v_company_card,'paid_order_count',v_count,
    'expected_cash_cents',v_expected,'counted_cash_cents',p_counted_cash_cents,
    'difference_cents',v_difference,'close_status',v_status,
    'closing_note',nullif(trim(coalesce(p_closing_note,'')),'')
  ));

  return jsonb_build_object(
    'id',v_session.id,'opened_at',v_session.opened_at,'closed_at',v_closed_at,
    'opening_cash_cents',v_session.opening_cash_cents,'cash_sales_cents',v_cash,'pix_sales_cents',v_pix,
    'card_sales_cents',v_card,'other_sales_cents',v_other,'total_sales_cents',v_total,
    'company_cash_received_cents',v_company_cash,'company_pix_received_cents',v_company_pix,
    'company_card_received_cents',v_company_card,'paid_order_count',v_count,
    'expected_cash_cents',v_expected,'counted_cash_cents',p_counted_cash_cents,
    'difference_cents',v_difference,'close_status',v_status
  );
end;
$function$;
revoke all on function public.close_cash_register(uuid,bigint,text) from public,anon;
grant execute on function public.close_cash_register(uuid,bigint,text) to authenticated;

commit;