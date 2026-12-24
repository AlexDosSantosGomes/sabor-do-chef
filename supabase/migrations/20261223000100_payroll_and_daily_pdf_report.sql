begin;

create table if not exists public.payroll_staff (
  id uuid primary key default gen_random_uuid(),
  full_name text not null check (length(trim(full_name)) between 2 and 100),
  job_title text not null default 'Funcionário' check (length(trim(job_title)) between 2 and 80),
  is_active boolean not null default true,
  created_by uuid not null references auth.users(id) on delete restrict,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index if not exists payroll_staff_active_name_idx
  on public.payroll_staff(is_active, full_name);

create table if not exists public.staff_daily_payments (
  id uuid primary key default gen_random_uuid(),
  cash_register_session_id uuid not null references public.cash_register_sessions(id) on delete restrict,
  staff_id uuid not null references public.payroll_staff(id) on delete restrict,
  amount_cents bigint not null check (amount_cents > 0 and amount_cents <= 1000000000),
  payment_method text not null check (payment_method in ('CASH','PIX')),
  created_by uuid not null references auth.users(id) on delete restrict,
  paid_at timestamptz not null default now(),
  created_at timestamptz not null default now()
);
create index if not exists staff_daily_payments_session_idx
  on public.staff_daily_payments(cash_register_session_id, paid_at);
create index if not exists staff_daily_payments_paid_at_idx
  on public.staff_daily_payments(paid_at desc);

alter table public.payroll_staff enable row level security;
alter table public.staff_daily_payments enable row level security;
revoke all on public.payroll_staff, public.staff_daily_payments from public, anon, authenticated;

create or replace function public.manage_payroll_staff(
  p_action text,
  p_staff_id uuid default null,
  p_full_name text default null,
  p_job_title text default null,
  p_is_active boolean default true
) returns jsonb
language plpgsql security definer
set search_path = public, private, pg_temp
as $$
declare v_row public.payroll_staff%rowtype;
begin
  if auth.uid() is null or not private.is_active_admin() then
    raise exception 'Acesso restrito ao administrador.';
  end if;
  if p_action='create' then
    if length(trim(coalesce(p_full_name,''))) not between 2 and 100 then raise exception 'Informe o nome completo do funcionário.'; end if;
    if length(trim(coalesce(p_job_title,''))) not between 2 and 80 then raise exception 'Informe a função do funcionário.'; end if;
    insert into public.payroll_staff(full_name,job_title,created_by)
    values(trim(p_full_name),trim(p_job_title),auth.uid()) returning * into v_row;
  elsif p_action='update' then
    if p_staff_id is null then raise exception 'Funcionário não informado.'; end if;
    if length(trim(coalesce(p_full_name,''))) not between 2 and 100 then raise exception 'Informe o nome completo do funcionário.'; end if;
    if length(trim(coalesce(p_job_title,''))) not between 2 and 80 then raise exception 'Informe a função do funcionário.'; end if;
    update public.payroll_staff set full_name=trim(p_full_name),job_title=trim(p_job_title),
      is_active=coalesce(p_is_active,true),updated_at=now()
    where id=p_staff_id returning * into v_row;
    if not found then raise exception 'Funcionário não encontrado.'; end if;
  elsif p_action='set_active' then
    if p_staff_id is null then raise exception 'Funcionário não informado.'; end if;
    update public.payroll_staff set is_active=coalesce(p_is_active,false),updated_at=now()
    where id=p_staff_id returning * into v_row;
    if not found then raise exception 'Funcionário não encontrado.'; end if;
  else
    raise exception 'Ação inválida.';
  end if;
  return to_jsonb(v_row);
end;
$$;
revoke all on function public.manage_payroll_staff(text,uuid,text,text,boolean) from public,anon;
grant execute on function public.manage_payroll_staff(text,uuid,text,text,boolean) to authenticated;

create or replace function public.list_payroll_staff()
returns jsonb
language plpgsql security definer
set search_path = public, private, pg_temp
as $$
declare v_role text; v_result jsonb;
begin
  if auth.uid() is null then raise exception 'Entre com sua conta.'; end if;
  if private.is_active_admin() then v_role:='ADMIN';
  elsif private.has_staff_role('SALON') then v_role:='SALON';
  else raise exception 'Acesso restrito ao administrador e ao salão.'; end if;
  select coalesce(jsonb_agg(jsonb_build_object('id',id,'full_name',full_name,'job_title',job_title,'is_active',is_active) order by full_name),'[]'::jsonb)
    into v_result
  from public.payroll_staff
  where v_role='ADMIN' or is_active=true;
  return v_result;
end;
$$;
revoke all on function public.list_payroll_staff() from public,anon;
grant execute on function public.list_payroll_staff() to authenticated;

create or replace function public.record_staff_daily_payment(
  p_session_id uuid,
  p_staff_id uuid,
  p_amount_cents bigint,
  p_payment_method text
) returns jsonb
language plpgsql security definer
set search_path = public, private, pg_temp
as $$
declare v_session public.cash_register_sessions%rowtype; v_staff public.payroll_staff%rowtype; v_id uuid;
begin
  if auth.uid() is null or not (private.is_active_admin() or private.has_staff_role('SALON')) then
    raise exception 'Acesso restrito ao administrador e ao salão.';
  end if;
  if p_amount_cents is null or p_amount_cents<=0 or p_amount_cents>1000000000 then raise exception 'Informe um valor de diária válido.'; end if;
  if p_payment_method not in ('CASH','PIX') then raise exception 'Selecione Dinheiro ou Pix.'; end if;
  select * into v_session from public.cash_register_sessions where id=p_session_id for update;
  if not found or v_session.closed_at is not null then raise exception 'É necessário ter um caixa aberto para registrar pagamentos.'; end if;
  if v_session.user_id<>auth.uid() and not private.is_active_admin() then raise exception 'Você só pode registrar pagamentos no caixa do seu login.'; end if;
  select * into v_staff from public.payroll_staff where id=p_staff_id and is_active=true;
  if not found then raise exception 'Selecione um funcionário ativo.'; end if;
  insert into public.staff_daily_payments(cash_register_session_id,staff_id,amount_cents,payment_method,created_by)
  values(p_session_id,p_staff_id,p_amount_cents,p_payment_method,auth.uid()) returning id into v_id;
  insert into public.audit_log(actor_user_id,action,entity_type,entity_id,details)
  values(auth.uid(),'STAFF_DAILY_PAYMENT_RECORDED','staff_daily_payment',v_id,
    jsonb_build_object('session_id',p_session_id,'staff_id',p_staff_id,'staff_name',v_staff.full_name,
      'amount_cents',p_amount_cents,'payment_method',p_payment_method));
  return jsonb_build_object('id',v_id,'staff_name',v_staff.full_name,'amount_cents',p_amount_cents,'payment_method',p_payment_method);
end;
$$;
revoke all on function public.record_staff_daily_payment(uuid,uuid,bigint,text) from public,anon;
grant execute on function public.record_staff_daily_payment(uuid,uuid,bigint,text) to authenticated;

create or replace function public.get_cash_session_staff_payments(p_session_id uuid)
returns jsonb
language plpgsql security definer
set search_path = public, private, pg_temp
as $$
declare v_session public.cash_register_sessions%rowtype; v_result jsonb;
begin
  if auth.uid() is null then raise exception 'Entre com sua conta.'; end if;
  select * into v_session from public.cash_register_sessions where id=p_session_id;
  if not found then raise exception 'Caixa não encontrado.'; end if;
  if v_session.user_id<>auth.uid() and not private.is_active_admin() then raise exception 'Acesso não autorizado.'; end if;
  select coalesce(jsonb_agg(jsonb_build_object('id',p.id,'staff_id',p.staff_id,'staff_name',s.full_name,
    'job_title',s.job_title,'amount_cents',p.amount_cents,'payment_method',p.payment_method,'paid_at',p.paid_at)
    order by p.paid_at,p.created_at),'[]'::jsonb)
  into v_result
  from public.staff_daily_payments p join public.payroll_staff s on s.id=p.staff_id
  where p.cash_register_session_id=p_session_id;
  return v_result;
end;
$$;
revoke all on function public.get_cash_session_staff_payments(uuid) from public,anon;
grant execute on function public.get_cash_session_staff_payments(uuid) to authenticated;

-- Novo fechamento: preserva a apuração de vendas existente e acrescenta conferência física
-- após descontar as diárias pagas em dinheiro.
create or replace function public.close_cash_register_v2(
  p_session_id uuid,
  p_counted_cash_cents bigint,
  p_closing_note text default null
) returns jsonb
language plpgsql security definer
set search_path = public, private, pg_temp
as $$
declare
  v_session public.cash_register_sessions%rowtype;
  v_sales bigint:=0;
  v_cash_payments bigint:=0;
  v_pix_payments bigint:=0;
  v_expected_cash bigint:=0;
  v_difference bigint:=0;
  v_result jsonb;
begin
  if auth.uid() is null then raise exception 'Entre com sua conta antes de fechar o caixa.'; end if;
  if p_counted_cash_cents is null or p_counted_cash_cents<0 or p_counted_cash_cents>1000000000 then
    raise exception 'Informe o dinheiro contado fisicamente no caixa.';
  end if;
  select * into v_session from public.cash_register_sessions where id=p_session_id for update;
  if not found then raise exception 'Abertura de caixa não encontrada.'; end if;
  if v_session.closed_at is not null then
    return jsonb_build_object('id',v_session.id,'already_closed',true,'close_status',v_session.close_status,
      'expected_cash_cents',v_session.expected_cash_cents,'counted_cash_cents',v_session.counted_cash_cents,
      'difference_cents',v_session.difference_cents);
  end if;
  if v_session.user_id<>auth.uid() and not private.is_active_admin() then raise exception 'Você só pode fechar o caixa do seu próprio login.'; end if;

  select coalesce(sum(o.total_cents),0)::bigint into v_sales
  from public.orders o
  where o.status<>'CANCELADO'::public.order_status
    and coalesce(o.is_fiado,false)=false
    and o.paid_at>=v_session.opened_at and o.paid_at<=now()
    and ((o.order_type='SALAO'::public.order_type and o.paid_by=v_session.user_id)
      or o.order_type in ('DELIVERY'::public.order_type,'PICKUP'::public.order_type));

  -- O fechamento legado calcula a quebra de vendas e mantém a auditoria já existente.
  v_result:=public.close_cash_register(p_session_id,v_sales, p_closing_note);
  if coalesce((v_result->>'already_closed')::boolean,false) then return v_result; end if;

  select * into v_session from public.cash_register_sessions where id=p_session_id;
  select
    coalesce(sum(amount_cents) filter(where payment_method='CASH'),0)::bigint,
    coalesce(sum(amount_cents) filter(where payment_method='PIX'),0)::bigint
  into v_cash_payments,v_pix_payments
  from public.staff_daily_payments where cash_register_session_id=p_session_id;

  v_expected_cash:=v_session.opening_cash_cents+coalesce(v_session.cash_sales_cents,0)
    +coalesce(v_session.company_cash_received_cents,0)-v_cash_payments;
  v_difference:=p_counted_cash_cents-v_expected_cash;

  update public.cash_register_sessions
  set expected_cash_cents=v_expected_cash,counted_cash_cents=p_counted_cash_cents,
      difference_cents=v_difference,
      close_status=case when v_difference=0 then 'CONFERIDO' else 'DIVERGENCIA' end
  where id=p_session_id;

  insert into public.audit_log(actor_user_id,action,entity_type,entity_id,details)
  values(auth.uid(),'CASH_REGISTER_CASH_RECONCILED','cash_register',p_session_id,
    jsonb_build_object('expected_cash_cents',v_expected_cash,'counted_cash_cents',p_counted_cash_cents,
      'difference_cents',v_difference,'staff_cash_payments_cents',v_cash_payments,
      'staff_pix_payments_cents',v_pix_payments,'close_status',case when v_difference=0 then 'CONFERIDO' else 'DIVERGENCIA' end));

  return v_result || jsonb_build_object('expected_cash_cents',v_expected_cash,
    'counted_cash_cents',p_counted_cash_cents,'difference_cents',v_difference,
    'staff_cash_payments_cents',v_cash_payments,'staff_pix_payments_cents',v_pix_payments,
    'close_status',case when v_difference=0 then 'CONFERIDO' else 'DIVERGENCIA' end);
end;
$$;
revoke all on function public.close_cash_register_v2(uuid,bigint,text) from public,anon;
grant execute on function public.close_cash_register_v2(uuid,bigint,text) to authenticated;

create or replace function public.get_daily_management_report(p_report_date date)
returns jsonb
language plpgsql security definer
set search_path = public, private, pg_temp
as $$
declare
  v_start timestamptz := p_report_date::timestamp at time zone 'America/Sao_Paulo';
  v_end timestamptz := (p_report_date+1)::timestamp at time zone 'America/Sao_Paulo';
  v_cash bigint:=0; v_pix bigint:=0; v_card bigint:=0; v_total bigint:=0;
  v_company_cash bigint:=0; v_company_pix bigint:=0; v_company_card bigint:=0;
  v_staff_cash bigint:=0; v_staff_pix bigint:=0;
  v_products jsonb; v_ranking jsonb; v_stock jsonb; v_payments jsonb; v_sessions jsonb;
begin
  if auth.uid() is null or not private.is_active_admin() then raise exception 'Relatório restrito ao administrador.'; end if;
  if p_report_date is null or p_report_date < date '2020-01-01' or p_report_date > (now() at time zone 'America/Sao_Paulo')::date then
    raise exception 'Selecione uma data válida.';
  end if;

  select
    coalesce(sum(o.total_cents) filter(where upper(coalesce(o.paid_payment_method,o.payment_method,'')) in ('CASH','DINHEIRO')),0)::bigint,
    coalesce(sum(o.total_cents) filter(where upper(coalesce(o.paid_payment_method,o.payment_method,''))='PIX'),0)::bigint,
    coalesce(sum(o.total_cents) filter(where upper(coalesce(o.paid_payment_method,o.payment_method,'')) in ('CARD','CARTAO','CARTÃO')),0)::bigint
  into v_cash,v_pix,v_card
  from public.orders o
  where o.paid_at>=v_start and o.paid_at<v_end
    and o.status<>'CANCELADO'::public.order_status and coalesce(o.is_fiado,false)=false;

  select
    coalesce(sum(amount_cents) filter(where payment_method='CASH'),0)::bigint,
    coalesce(sum(amount_cents) filter(where payment_method='PIX'),0)::bigint,
    coalesce(sum(amount_cents) filter(where payment_method='CARD'),0)::bigint
  into v_company_cash,v_company_pix,v_company_card
  from public.company_payments where received_at>=v_start and received_at<v_end;

  v_cash:=v_cash+v_company_cash;
  v_pix:=v_pix+v_company_pix;
  v_card:=v_card+v_company_card;
  v_total:=v_cash+v_pix+v_card;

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
    where o.paid_at>=v_start and o.paid_at<v_end
      and o.status<>'CANCELADO'::public.order_status and coalesce(o.is_fiado,false)=false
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
    where o.paid_at>=v_start and o.paid_at<v_end
      and o.status<>'CANCELADO'::public.order_status and coalesce(o.is_fiado,false)=false
      and lower(coalesce(c.name,'')) not in ('bebidas','sobremesas')
    group by oi.product_name_snapshot
  ) x;

  select coalesce(jsonb_agg(jsonb_build_object('product_name',p.name,'category_name',c.name,'stock_quantity',p.stock_quantity) order by c.name,p.name),'[]'::jsonb)
  into v_stock
  from public.products p join public.categories c on c.id=p.category_id
  where lower(c.name) in ('bebidas','sobremesas') and p.active=true;

  select coalesce(jsonb_agg(jsonb_build_object('staff_name',s.full_name,'job_title',s.job_title,
    'amount_cents',p.amount_cents,'payment_method',p.payment_method,'paid_at',p.paid_at,
    'session_id',p.cash_register_session_id) order by p.paid_at,s.full_name),'[]'::jsonb)
  into v_payments
  from public.staff_daily_payments p join public.payroll_staff s on s.id=p.staff_id
  where p.paid_at>=v_start and p.paid_at<v_end;

  select coalesce(jsonb_agg(jsonb_build_object('id',s.id,'role',s.role,'opened_at',s.opened_at,'closed_at',s.closed_at,
    'opening_cash_cents',s.opening_cash_cents,'cash_sales_cents',s.cash_sales_cents,
    'pix_sales_cents',s.pix_sales_cents,'card_sales_cents',s.card_sales_cents,
    'company_cash_received_cents',s.company_cash_received_cents,'company_pix_received_cents',s.company_pix_received_cents,
    'company_card_received_cents',s.company_card_received_cents,'expected_cash_cents',s.expected_cash_cents,
    'counted_cash_cents',s.counted_cash_cents,'difference_cents',s.difference_cents,'close_status',s.close_status,
    'opened_by',coalesce(nullif(u.raw_user_meta_data->>'display_name',''),u.email,s.user_id::text))
    order by s.opened_at),'[]'::jsonb)
  into v_sessions
  from public.cash_register_sessions s left join auth.users u on u.id=s.user_id
  where s.opened_at>=v_start and s.opened_at<v_end;

  return jsonb_build_object(
    'report_date',p_report_date,
    'cash_entries_cents',v_cash,
    'pix_entries_cents',v_pix,
    'card_entries_cents',v_card,
    'pix_card_entries_cents',v_pix+v_card,
    'total_entries_cents',v_total,
    'staff_cash_payments_cents',v_staff_cash,
    'staff_pix_payments_cents',v_staff_pix,
    'staff_total_payments_cents',v_staff_cash+v_staff_pix,
    'cash_balance_cents',coalesce((select sum(opening_cash_cents+coalesce(cash_sales_cents,0)+coalesce(company_cash_received_cents,0)) from public.cash_register_sessions where opened_at>=v_start and opened_at<v_end),0)-v_staff_cash,
    'pix_balance_cents',v_pix-v_staff_pix,
    'card_receivable_cents',v_card,
    'products',v_products,'ranking',v_ranking,'stock',v_stock,'staff_payments',v_payments,'cash_sessions',v_sessions
  );
end;
$$;
revoke all on function public.get_daily_management_report(date) from public,anon;
grant execute on function public.get_daily_management_report(date) to authenticated;

commit;