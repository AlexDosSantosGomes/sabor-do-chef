-- Abertura/fechamento individual de caixa com conferência por login.
-- Vendas do salão e delivery passam a ser vinculadas ao usuário que recebeu o pagamento.

begin;

create table if not exists public.cash_register_sessions (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id) on delete restrict,
  role text not null check (role in ('ADMIN','SALON','DELIVERY')),
  opened_at timestamptz not null default now(),
  opening_cash_cents bigint not null check (opening_cash_cents >= 0),
  closed_at timestamptz,
  closed_by uuid references auth.users(id) on delete set null,
  cash_sales_cents bigint,
  pix_sales_cents bigint,
  card_sales_cents bigint,
  other_sales_cents bigint,
  total_sales_cents bigint,
  paid_order_count integer,
  expected_cash_cents bigint,
  counted_cash_cents bigint,
  difference_cents bigint,
  close_status text not null default 'ABERTO'
    check (close_status in ('ABERTO','CONFERIDO','DIVERGENCIA')),
  closing_note text,
  created_at timestamptz not null default now(),
  constraint cash_register_close_fields_consistent check (
    (closed_at is null and counted_cash_cents is null and difference_cents is null)
    or
    (closed_at is not null and counted_cash_cents is not null and difference_cents is not null)
  )
);

create unique index if not exists cash_register_one_open_per_user
  on public.cash_register_sessions(user_id) where closed_at is null;
create index if not exists cash_register_sessions_opened_at_idx
  on public.cash_register_sessions(opened_at desc);
create index if not exists cash_register_sessions_user_opened_idx
  on public.cash_register_sessions(user_id,opened_at desc);

alter table public.cash_register_sessions enable row level security;
drop policy if exists cash_register_sessions_read_own_or_admin on public.cash_register_sessions;
create policy cash_register_sessions_read_own_or_admin
  on public.cash_register_sessions for select to authenticated
  using (user_id=(select auth.uid()) or private.is_active_admin());

grant select on public.cash_register_sessions to authenticated;
revoke insert, update, delete on public.cash_register_sessions from anon, authenticated;

create or replace function public.open_cash_register(p_opening_cash_cents bigint)
returns jsonb
language plpgsql
security definer
set search_path = public, private, pg_temp
as $$
declare
  v_role text;
  v_id uuid;
  v_opened_at timestamptz;
begin
  if (select auth.uid()) is null then raise exception 'Entre com sua conta antes de abrir o caixa.'; end if;
  if p_opening_cash_cents is null or p_opening_cash_cents < 0 or p_opening_cash_cents > 1000000000 then
    raise exception 'Informe um valor inicial válido.';
  end if;
  if private.is_active_admin() then v_role := 'ADMIN';
  elsif private.has_staff_role('SALON') then v_role := 'SALON';
  elsif private.has_staff_role('DELIVERY') then v_role := 'DELIVERY';
  else raise exception 'Seu login não possui permissão para operar o caixa.'; end if;

  insert into public.cash_register_sessions(user_id,role,opening_cash_cents)
  values((select auth.uid()),v_role,p_opening_cash_cents)
  returning id,opened_at into v_id,v_opened_at;

  insert into public.audit_log(actor_user_id,action,entity_type,entity_id,details)
  values((select auth.uid()),'CASH_REGISTER_OPENED','cash_register',v_id,
    jsonb_build_object('role',v_role,'opening_cash_cents',p_opening_cash_cents,'opened_at',v_opened_at));

  return jsonb_build_object('id',v_id,'role',v_role,'opened_at',v_opened_at,
    'opening_cash_cents',p_opening_cash_cents,'close_status','ABERTO');
exception when unique_violation then
  raise exception 'Este login já possui um caixa aberto. Feche o caixa atual antes de abrir outro.';
end;
$$;
revoke all on function public.open_cash_register(bigint) from public,anon;
grant execute on function public.open_cash_register(bigint) to authenticated;

create or replace function public.close_cash_register(
  p_session_id uuid,
  p_counted_cash_cents bigint,
  p_closing_note text default null
)
returns jsonb
language plpgsql
security definer
set search_path = public, private, pg_temp
as $$
declare
  v_session public.cash_register_sessions%rowtype;
  v_closed_at timestamptz := now();
  v_cash bigint := 0;
  v_pix bigint := 0;
  v_card bigint := 0;
  v_other bigint := 0;
  v_total bigint := 0;
  v_count integer := 0;
  v_expected bigint := 0;
  v_difference bigint := 0;
  v_status text;
begin
  if (select auth.uid()) is null then raise exception 'Entre com sua conta antes de fechar o caixa.'; end if;
  if p_counted_cash_cents is null or p_counted_cash_cents < 0 or p_counted_cash_cents > 1000000000 then
    raise exception 'Informe o dinheiro contado no caixa.';
  end if;
  if length(coalesce(p_closing_note,'')) > 300 then raise exception 'A observação deve ter até 300 caracteres.'; end if;

  select * into v_session from public.cash_register_sessions where id=p_session_id for update;
  if not found then raise exception 'Abertura de caixa não encontrada.'; end if;
  if v_session.user_id <> (select auth.uid()) and not private.is_active_admin() then
    raise exception 'Você só pode fechar o caixa do seu próprio login.';
  end if;
  if v_session.closed_at is not null then
    return jsonb_build_object('id',v_session.id,'already_closed',true,
      'opening_cash_cents',v_session.opening_cash_cents,'cash_sales_cents',v_session.cash_sales_cents,
      'pix_sales_cents',v_session.pix_sales_cents,'card_sales_cents',v_session.card_sales_cents,
      'total_sales_cents',v_session.total_sales_cents,'expected_cash_cents',v_session.expected_cash_cents,
      'counted_cash_cents',v_session.counted_cash_cents,'difference_cents',v_session.difference_cents,
      'close_status',v_session.close_status,'closed_at',v_session.closed_at);
  end if;

  select
    coalesce(sum(o.total_cents) filter (where upper(coalesce(o.paid_payment_method,o.payment_method,'')) in ('CASH','DINHEIRO')),0)::bigint,
    coalesce(sum(o.total_cents) filter (where upper(coalesce(o.paid_payment_method,o.payment_method,''))='PIX'),0)::bigint,
    coalesce(sum(o.total_cents) filter (where upper(coalesce(o.paid_payment_method,o.payment_method,'')) in ('CARD','CARTAO','CARTÃO')),0)::bigint,
    coalesce(sum(o.total_cents) filter (where upper(coalesce(o.paid_payment_method,o.payment_method,'')) not in ('CASH','DINHEIRO','PIX','CARD','CARTAO','CARTÃO')),0)::bigint,
    count(*)::integer
  into v_cash,v_pix,v_card,v_other,v_count
  from public.orders o
  where o.paid_by=v_session.user_id
    and o.paid_at >= v_session.opened_at
    and o.paid_at <= v_closed_at
    and o.status <> 'CANCELADO'::public.order_status;

  v_total := v_cash + v_pix + v_card + v_other;
  v_expected := v_session.opening_cash_cents + v_cash;
  v_difference := p_counted_cash_cents - v_expected;
  v_status := case when v_difference=0 then 'CONFERIDO' else 'DIVERGENCIA' end;

  update public.cash_register_sessions
     set closed_at=v_closed_at,closed_by=(select auth.uid()),
         cash_sales_cents=v_cash,pix_sales_cents=v_pix,card_sales_cents=v_card,
         other_sales_cents=v_other,total_sales_cents=v_total,paid_order_count=v_count,
         expected_cash_cents=v_expected,counted_cash_cents=p_counted_cash_cents,
         difference_cents=v_difference,close_status=v_status,
         closing_note=nullif(trim(coalesce(p_closing_note,'')),'')
   where id=v_session.id;

  insert into public.audit_log(actor_user_id,action,entity_type,entity_id,details)
  values((select auth.uid()),'CASH_REGISTER_CLOSED','cash_register',v_session.id,
    jsonb_build_object('role',v_session.role,'opened_at',v_session.opened_at,'closed_at',v_closed_at,
      'opening_cash_cents',v_session.opening_cash_cents,'cash_sales_cents',v_cash,
      'pix_sales_cents',v_pix,'card_sales_cents',v_card,'other_sales_cents',v_other,
      'total_sales_cents',v_total,'paid_order_count',v_count,'expected_cash_cents',v_expected,
      'counted_cash_cents',p_counted_cash_cents,'difference_cents',v_difference,
      'close_status',v_status,'closing_note',nullif(trim(coalesce(p_closing_note,'')),'')));

  return jsonb_build_object('id',v_session.id,'opened_at',v_session.opened_at,'closed_at',v_closed_at,
    'opening_cash_cents',v_session.opening_cash_cents,'cash_sales_cents',v_cash,
    'pix_sales_cents',v_pix,'card_sales_cents',v_card,'other_sales_cents',v_other,
    'total_sales_cents',v_total,'paid_order_count',v_count,'expected_cash_cents',v_expected,
    'counted_cash_cents',p_counted_cash_cents,'difference_cents',v_difference,'close_status',v_status);
end;
$$;
revoke all on function public.close_cash_register(uuid,bigint,text) from public,anon;
grant execute on function public.close_cash_register(uuid,bigint,text) to authenticated;

create or replace function public.get_cash_register_audit(p_start_date date,p_end_date date)
returns jsonb
language plpgsql
security definer
set search_path = public, private, pg_temp
as $$
declare v_result jsonb;
begin
  if (select auth.uid()) is null or not private.is_active_admin() then
    raise exception 'Acesso restrito ao administrador.';
  end if;
  if p_start_date is null or p_end_date is null or p_end_date < p_start_date or p_end_date-p_start_date > 366 then
    raise exception 'Informe um período válido de até 1 ano.';
  end if;

  select coalesce(jsonb_agg(to_jsonb(x) order by x.opened_at desc),'[]'::jsonb)
    into v_result
  from (
    select s.id,s.role,s.opened_at,s.opening_cash_cents,s.closed_at,
      s.cash_sales_cents,s.pix_sales_cents,s.card_sales_cents,s.other_sales_cents,
      s.total_sales_cents,s.paid_order_count,s.expected_cash_cents,s.counted_cash_cents,
      s.difference_cents,s.close_status,s.closing_note,
      coalesce(nullif(open_user.raw_user_meta_data->>'display_name',''),
        nullif(open_admin.display_name,''),open_user.email,s.user_id::text) as opened_by_name,
      open_user.email as opened_by_email,
      coalesce(nullif(close_user.raw_user_meta_data->>'display_name',''),
        nullif(close_admin.display_name,''),close_user.email) as closed_by_name,
      close_user.email as closed_by_email
    from public.cash_register_sessions s
    left join auth.users open_user on open_user.id=s.user_id
    left join public.admin_profiles open_admin on open_admin.user_id=s.user_id
    left join auth.users close_user on close_user.id=s.closed_by
    left join public.admin_profiles close_admin on close_admin.user_id=s.closed_by
    where s.opened_at >= (p_start_date::timestamp at time zone 'America/Sao_Paulo')
      and s.opened_at < ((p_end_date+1)::timestamp at time zone 'America/Sao_Paulo')
    order by s.opened_at desc
    limit 500
  ) x;
  return v_result;
end;
$$;
revoke all on function public.get_cash_register_audit(date,date) from public,anon;
grant execute on function public.get_cash_register_audit(date,date) to authenticated;

create or replace function public.close_dining_tab_with_payment(
  p_tab_id uuid,
  p_payment_method text,
  p_closing_note text default null
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $function$
declare
  v_total bigint;
  v_status text;
  v_table_id uuid;
  v_table_number integer;
  v_job uuid;
begin
  if (select auth.uid()) is null then
    raise exception 'É necessário entrar com uma conta autorizada.';
  end if;
  if not (private.is_active_admin() or private.has_staff_role('SALON')) then
    raise exception 'Acesso restrito à equipe do salão.';
  end if;
  if p_payment_method is null or p_payment_method not in ('DINHEIRO', 'PIX', 'CARTAO') then
    raise exception 'Selecione uma forma de pagamento válida.';
  end if;
  if length(coalesce(p_closing_note, '')) > 300 then
    raise exception 'Observação deve ter até 300 caracteres.';
  end if;

  select status, table_id into v_status, v_table_id
    from public.dining_tabs where id = p_tab_id for update;
  if not found then raise exception 'Comanda não encontrada.'; end if;

  if v_status = 'CLOSED' then
    select id into v_job from public.print_jobs
     where dining_tab_id = p_tab_id and job_type = 'TAB_CLOSE';
    select paid_total_cents into v_total from public.dining_tabs where id = p_tab_id;
    return jsonb_build_object('tab_id',p_tab_id,'total_cents',coalesce(v_total,0),'already_closed',true,'print_job_id',v_job);
  end if;

  if not exists (
    select 1 from public.cash_register_sessions
     where user_id=(select auth.uid()) and closed_at is null
  ) then
    raise exception 'Abra seu caixa antes de receber pagamentos e fechar a comanda.';
  end if;

  if exists (
    select 1 from public.orders
     where dining_tab_id = p_tab_id
       and status in ('RECEBIDO'::public.order_status, 'AGUARDANDO_APROVACAO'::public.order_status)
  ) then
    raise exception 'Há pedidos aguardando aceite ou recusa. Resolva-os antes de fechar a conta.';
  end if;

  select coalesce(sum(total_cents), 0) into v_total
    from public.orders
   where dining_tab_id = p_tab_id and status <> 'CANCELADO'::public.order_status;
  select table_number into v_table_number from public.restaurant_tables where id = v_table_id;

  update public.dining_tabs
     set status='CLOSED', closed_by=(select auth.uid()), closed_at=now(),
         closing_note=nullif(trim(coalesce(p_closing_note,'')),''),
         payment_method=p_payment_method, paid_total_cents=v_total
   where id=p_tab_id;

  update public.orders set status='ENTREGUE'
   where dining_tab_id=p_tab_id
     and status in ('APROVADO'::public.order_status,'ENVIADO_IMPRESSAO'::public.order_status,
                    'IMPRESSO'::public.order_status,'FALHA_IMPRESSAO'::public.order_status);

  insert into public.print_jobs(job_type,dining_tab_id,status,attempt_count,next_attempt_at)
  values('TAB_CLOSE',p_tab_id,'PENDENTE',0,now())
  on conflict (dining_tab_id) where job_type='TAB_CLOSE' do nothing
  returning id into v_job;
  if v_job is null then
    select id into v_job from public.print_jobs where dining_tab_id=p_tab_id and job_type='TAB_CLOSE';
  end if;

  return jsonb_build_object('tab_id',p_tab_id,'table_number',v_table_number,'total_cents',v_total,
    'payment_method',p_payment_method,'print_job_id',v_job,'print_queued',true);
end;
$function$;
revoke all on function public.close_dining_tab_with_payment(uuid,text,text) from public,anon;
grant execute on function public.close_dining_tab_with_payment(uuid,text,text) to authenticated;

create or replace function public.set_delivery_order_action(p_order_id uuid,p_action text,p_reason text default null)
returns boolean language plpgsql security definer set search_path=public,pg_temp as $$
declare v_status public.order_status; v_type public.order_type;
begin
 if (select auth.uid()) is null then raise exception 'É necessário entrar com uma conta autorizada.'; end if;
 if not (private.is_active_admin() or private.has_staff_role('DELIVERY')) then raise exception 'Acesso restrito à equipe de entrega.'; end if;
 select order_type,status into v_type,v_status from public.orders where id=p_order_id for update;
 if not found then raise exception 'Pedido não encontrado.'; end if;
 if v_type not in ('DELIVERY'::public.order_type,'PICKUP'::public.order_type) then raise exception 'Este pedido não pertence à entrega ou retirada.'; end if;
 if p_action='APPROVE' then
  if v_status not in ('RECEBIDO'::public.order_status,'AGUARDANDO_APROVACAO'::public.order_status) then raise exception 'Este pedido não está aguardando aprovação.'; end if;
  update public.orders set status='APROVADO',approved_by=case when private.is_active_admin() then (select auth.uid()) else null end,approved_at=now(),cancellation_reason=null,cancelled_at=null where id=p_order_id;
 elsif p_action='REJECT' then
  if v_status not in ('RECEBIDO'::public.order_status,'AGUARDANDO_APROVACAO'::public.order_status) then raise exception 'Somente pedidos aguardando aprovação podem ser recusados.'; end if;
  if length(trim(coalesce(p_reason,'')))<3 or length(p_reason)>300 then raise exception 'Informe o motivo da recusa (3 a 300 caracteres).'; end if;
  update public.orders set status='CANCELADO',cancellation_reason=trim(p_reason),cancelled_at=now() where id=p_order_id;
 elsif p_action='DELIVER' then
  if v_status not in ('APROVADO'::public.order_status,'ENVIADO_IMPRESSAO'::public.order_status,'IMPRESSO'::public.order_status,'FALHA_IMPRESSAO'::public.order_status) then raise exception 'Somente pedidos aprovados podem ser marcados como entregues.'; end if;
  if not exists (
    select 1 from public.cash_register_sessions
     where user_id=(select auth.uid()) and closed_at is null
  ) then
    raise exception 'Abra seu caixa antes de marcar o pedido como entregue ou retirado.';
  end if;
  update public.orders
     set status='ENTREGUE',
         paid_by=(select auth.uid()),
         paid_at=now(),
         paid_payment_method=case upper(coalesce(payment_method,''))
           when 'CASH' then 'CASH'
           when 'DINHEIRO' then 'CASH'
           when 'PIX' then 'PIX'
           when 'CARD' then 'CARD'
           when 'CARTAO' then 'CARD'
           when 'CARTÃO' then 'CARD'
           else null
         end
   where id=p_order_id;
 else raise exception 'Ação inválida.';
 end if;
 return true;
end; $$;
revoke all on function public.set_delivery_order_action(uuid,text,text) from public,anon;
grant execute on function public.set_delivery_order_action(uuid,text,text) to authenticated;

commit;
