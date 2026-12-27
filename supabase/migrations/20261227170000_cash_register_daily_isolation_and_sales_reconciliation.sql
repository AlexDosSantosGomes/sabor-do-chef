begin;

-- Identifica explicitamente o dia operacional de cada abertura.
alter table public.cash_register_sessions
  add column if not exists business_date date;

update public.cash_register_sessions
set business_date = (opened_at at time zone 'America/Sao_Paulo')::date
where business_date is null;

alter table public.cash_register_sessions
  alter column business_date set default ((now() at time zone 'America/Sao_Paulo')::date),
  alter column business_date set not null;

-- Uma sessão que atravessa a virada do dia é expirada, não fechada financeiramente.
alter table public.cash_register_sessions
  drop constraint if exists cash_register_sessions_close_status_check;
alter table public.cash_register_sessions
  add constraint cash_register_sessions_close_status_check
  check (close_status in ('ABERTO','CONFERIDO','DIVERGENCIA','EXPIRADO'));

create index if not exists cash_register_sessions_business_date_idx
  on public.cash_register_sessions(business_date, user_id);

-- Impede que uma abertura esquecida atravesse a virada do dia e capture
-- vendas do expediente seguinte. O funcionário precisa resolver a anterior.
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
  v_business_date date := (now() at time zone 'America/Sao_Paulo')::date;
  v_open_session public.cash_register_sessions%rowtype;
begin
  if auth.uid() is null then raise exception 'Entre com sua conta antes de abrir o caixa.'; end if;
  if p_opening_cash_cents is null or p_opening_cash_cents < 0 or p_opening_cash_cents > 1000000000 then
    raise exception 'Informe um valor inicial válido.';
  end if;

  select * into v_open_session
  from public.cash_register_sessions
  where user_id = auth.uid() and closed_at is null
  order by opened_at desc
  limit 1
  for update;

  if found then
    if v_open_session.business_date < v_business_date then
      -- A sessão que atravessou a virada do dia expira sem fechamento financeiro.
      -- Ela não pode receber vendas nem valores do novo expediente.
      update public.cash_register_sessions
      set closed_at = v_business_date::timestamp at time zone 'America/Sao_Paulo',
          closed_by = null,
          counted_cash_cents = 0,
          difference_cents = 0,
          close_status = 'EXPIRADO'
      where id = v_open_session.id and closed_at is null;

      insert into public.audit_log(actor_user_id,action,entity_type,entity_id,details)
      values(auth.uid(),'CASH_REGISTER_EXPIRED','cash_register',v_open_session.id,
        jsonb_build_object('business_date',v_open_session.business_date,
          'expired_on',v_business_date,
          'reason','Abertura não foi fechada no mesmo dia.'));
    else
      raise exception 'Este login já possui um caixa aberto hoje. Feche o caixa atual antes de abrir outro.';
    end if;
  end if;

  if private.is_active_admin() then v_role := 'ADMIN';
  elsif private.has_staff_role('SALON') then v_role := 'SALON';
  elsif private.has_staff_role('DELIVERY') then v_role := 'DELIVERY';
  else raise exception 'Seu login não possui permissão para operar o caixa.'; end if;

  insert into public.cash_register_sessions(user_id,role,opening_cash_cents,business_date)
  values(auth.uid(),v_role,p_opening_cash_cents,v_business_date)
  returning id,opened_at into v_id,v_opened_at;

  insert into public.audit_log(actor_user_id,action,entity_type,entity_id,details)
  values(auth.uid(),'CASH_REGISTER_OPENED','cash_register',v_id,
    jsonb_build_object('role',v_role,'opening_cash_cents',p_opening_cash_cents,
      'opened_at',v_opened_at,'business_date',v_business_date));

  return jsonb_build_object('id',v_id,'role',v_role,'opened_at',v_opened_at,
    'business_date',v_business_date,'opening_cash_cents',p_opening_cash_cents,
    'close_status','ABERTO');
exception when unique_violation then
  raise exception 'Este login já possui um caixa aberto. Feche o caixa atual antes de abrir outro.';
end;
$$;
revoke all on function public.open_cash_register(bigint) from public,anon;
grant execute on function public.open_cash_register(bigint) to authenticated;

-- Fecha e concilia em uma única operação. Não chama a rotina legada que
-- somava pedidos desde a abertura até o horário do fechamento e gerava
-- uma auditoria intermediária com vendas de datas diferentes.
create or replace function public.close_cash_register_with_purchases(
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
set search_path = public, private, pg_temp
as $$
declare
 v_session public.cash_register_sessions%rowtype;
 v_closed_at timestamptz := now();
 v_day_start timestamptz;
 v_day_end timestamptz;
 v_cash_sales bigint := 0;
 v_pix_sales bigint := 0;
 v_card_sales bigint := 0;
 v_other_sales bigint := 0;
 v_total_sales bigint := 0;
 v_order_count integer := 0;
 v_counted_cash_sales bigint := 0;
 v_staff_cash_payments bigint := 0;
 v_counted_methods_total bigint := 0;
 v_methods_difference bigint := 0;
 v_status text;
begin
 if auth.uid() is null then raise exception 'Entre com sua conta antes de fechar o caixa.'; end if;
 if p_counted_cash_cents is null or p_counted_pix_cents is null or p_counted_card_cents is null
   or least(p_counted_cash_cents,p_counted_pix_cents,p_counted_card_cents) < 0
   or greatest(p_counted_cash_cents,p_counted_pix_cents,p_counted_card_cents) > 1000000000 then
  raise exception 'Informe valores válidos para Dinheiro, Pix e Cartão.';
 end if;
 if p_day_purchases_cents is null or p_cashbox_purchases_cents is null
   or p_cash_left_for_next_day_cents is null
   or least(p_day_purchases_cents,p_cashbox_purchases_cents,p_cash_left_for_next_day_cents) < 0
   or greatest(p_day_purchases_cents,p_cashbox_purchases_cents,p_cash_left_for_next_day_cents) > 1000000000 then
  raise exception 'Informe valores válidos para compras e dinheiro deixado para amanhã.';
 end if;
 if p_counted_cash_cents + p_cashbox_purchases_cents > 1000000000 then
  raise exception 'O dinheiro contado somado às compras em espécie ultrapassa o limite permitido.';
 end if;
 if length(coalesce(p_closing_note,'')) > 300 then
  raise exception 'A observação deve ter até 300 caracteres.';
 end if;

 select * into v_session
 from public.cash_register_sessions
 where id = p_session_id
 for update;
 if not found then raise exception 'Abertura de caixa não encontrada.'; end if;
 if v_session.user_id <> auth.uid() and not private.is_active_admin() then
  raise exception 'Você só pode fechar o caixa do seu próprio login.';
 end if;
 if v_session.closed_at is not null then
  return jsonb_build_object('id',v_session.id,'already_closed',true,
    'business_date',v_session.business_date,'close_status',v_session.close_status,
    'expected_methods_total_cents',coalesce(v_session.total_sales_cents,0),
    'counted_methods_total_cents',v_session.counted_methods_total_cents,
    'methods_total_difference_cents',v_session.methods_total_difference_cents);
 end if;
 if v_session.business_date <> (now() at time zone 'America/Sao_Paulo')::date then
  raise exception 'O caixa deve ser aberto e fechado no mesmo dia. Esta abertura venceu e não pode ser usada no expediente atual.';
 end if;
 if v_session.role not in ('ADMIN','SALON') then
  raise exception 'Este caixa não pertence a uma operação autorizada.';
 end if;
 if not private.is_active_admin() and not private.has_staff_role('SALON') then
  raise exception 'O fechamento de caixa está disponível apenas para o administrador e funcionários do salão.';
 end if;
 if v_session.business_date is null then
  raise exception 'A abertura não possui uma data de expediente. Solicite ao administrador a regularização.';
 end if;

 v_day_start := v_session.business_date::timestamp at time zone 'America/Sao_Paulo';
 v_day_end := (v_session.business_date + 1)::timestamp at time zone 'America/Sao_Paulo';

 select
  coalesce(sum(o.total_cents) filter(where upper(coalesce(o.paid_payment_method,o.payment_method,'')) in ('CASH','DINHEIRO')),0)::bigint,
  coalesce(sum(o.total_cents) filter(where upper(coalesce(o.paid_payment_method,o.payment_method,''))='PIX'),0)::bigint,
  coalesce(sum(o.total_cents) filter(where upper(coalesce(o.paid_payment_method,o.payment_method,'')) in ('CARD','CARTAO','CARTÃO')),0)::bigint,
  coalesce(sum(o.total_cents) filter(where upper(coalesce(o.paid_payment_method,o.payment_method,'')) not in ('CASH','DINHEIRO','PIX','CARD','CARTAO','CARTÃO')),0)::bigint,
  coalesce(sum(o.total_cents),0)::bigint,
  count(*)::integer
 into v_cash_sales,v_pix_sales,v_card_sales,v_other_sales,v_total_sales,v_order_count
 from public.orders o
 where o.status <> 'CANCELADO'::public.order_status
   and coalesce(o.is_fiado,false) = false
   and (
    (o.order_type = 'SALAO'::public.order_type
      and o.paid_at >= v_day_start and o.paid_at < v_day_end
      and o.paid_at <= v_closed_at)
    or
    (o.order_type in ('DELIVERY'::public.order_type,'PICKUP'::public.order_type)
      and o.status = 'ENTREGUE'::public.order_status
      and coalesce(o.paid_at,o.created_at) >= v_day_start
      and coalesce(o.paid_at,o.created_at) < v_day_end
      and coalesce(o.paid_at,o.created_at) <= v_closed_at)
   );

 -- O funcionário conta o dinheiro físico que sobrou no fim do dia, incluindo
 -- o fundo inicial e depois das diárias pagas em espécie e das compras do caixa.
 -- Recompomos essas saídas para comparar o valor bruto das vendas.
 select coalesce(sum(amount_cents),0)::bigint
 into v_staff_cash_payments
 from public.staff_daily_payments
 where cash_register_session_id = p_session_id and payment_method = 'CASH';

 v_counted_cash_sales := p_counted_cash_cents
   - coalesce(v_session.opening_cash_cents,0)
   + p_cashbox_purchases_cents
   + v_staff_cash_payments;
 v_counted_methods_total := v_counted_cash_sales + p_counted_pix_cents + p_counted_card_cents;
 v_methods_difference := v_counted_methods_total - v_total_sales;
 v_status := case when v_methods_difference = 0 then 'CONFERIDO' else 'DIVERGENCIA' end;

 update public.cash_register_sessions
 set closed_at = v_closed_at,
     closed_by = auth.uid(),
     cash_sales_cents = v_cash_sales,
     pix_sales_cents = v_pix_sales,
     card_sales_cents = v_card_sales,
     other_sales_cents = v_other_sales,
     total_sales_cents = v_total_sales,
     paid_order_count = v_order_count,
     counted_cash_cents = p_counted_cash_cents,
     expected_cash_cents = null,
     difference_cents = v_methods_difference,
     counted_cash_received_cents = v_counted_cash_sales,
     counted_pix_received_cents = p_counted_pix_cents,
     counted_card_received_cents = p_counted_card_cents,
     counted_methods_total_cents = v_counted_methods_total,
     methods_total_difference_cents = v_methods_difference,
     day_purchases_cents = p_day_purchases_cents,
     cashbox_purchases_cents = p_cashbox_purchases_cents,
     cash_left_for_next_day_cents = p_cash_left_for_next_day_cents,
     close_status = v_status,
     closing_note = nullif(trim(coalesce(p_closing_note,'')),'')
 where id = v_session.id;

 insert into public.audit_log(actor_user_id,action,entity_type,entity_id,details)
 values(auth.uid(),'CASH_REGISTER_CLOSED','cash_register',v_session.id,
  jsonb_build_object(
   'business_date',v_session.business_date,
   'opened_at',v_session.opened_at,
   'closed_at',v_closed_at,
   'opening_cash_cents',v_session.opening_cash_cents,
   'system_cash_sales_cents',v_cash_sales,
   'system_pix_sales_cents',v_pix_sales,
   'system_card_sales_cents',v_card_sales,
   'system_other_sales_cents',v_other_sales,
   'system_total_sales_cents',v_total_sales,
   'paid_order_count',v_order_count,
   'counted_cash_physical_cents',p_counted_cash_cents,
   'opening_cash_subtracted_cents',v_session.opening_cash_cents,
   'cashbox_purchases_readded_cents',p_cashbox_purchases_cents,
   'staff_cash_payments_readded_cents',v_staff_cash_payments,
   'counted_cash_sales_cents',v_counted_cash_sales,
   'counted_pix_received_cents',p_counted_pix_cents,
   'counted_card_received_cents',p_counted_card_cents,
   'counted_methods_total_cents',v_counted_methods_total,
   'methods_total_difference_cents',v_methods_difference,
   'day_purchases_cents_informational',p_day_purchases_cents,
   'cashbox_purchases_cents',p_cashbox_purchases_cents,
   'cash_left_for_next_day_cents_informational',p_cash_left_for_next_day_cents,
   'close_status',v_status,
   'closing_note',nullif(trim(coalesce(p_closing_note,'')), ''))
  ));

 return jsonb_build_object(
  'id',v_session.id,
  'business_date',v_session.business_date,
  'opened_at',v_session.opened_at,
  'closed_at',v_closed_at,
  'opening_cash_cents',v_session.opening_cash_cents,
  'cash_sales_cents',v_cash_sales,
  'pix_sales_cents',v_pix_sales,
  'card_sales_cents',v_card_sales,
  'other_sales_cents',v_other_sales,
  'total_sales_cents',v_total_sales,
  'paid_order_count',v_order_count,
  'counted_cash_received_cents',v_counted_cash_sales,
  'counted_pix_received_cents',p_counted_pix_cents,
  'counted_card_received_cents',p_counted_card_cents,
  'counted_methods_total_cents',v_counted_methods_total,
  'expected_methods_total_cents',v_total_sales,
  'methods_total_difference_cents',v_methods_difference,
  'difference_cents',v_methods_difference,
  'day_purchases_cents',p_day_purchases_cents,
  'cashbox_purchases_cents',p_cashbox_purchases_cents,
  'cash_left_for_next_day_cents',p_cash_left_for_next_day_cents,
  'close_status',v_status
 );
end;
$$;

revoke all on function public.close_cash_register_with_purchases(uuid,bigint,bigint,bigint,text,bigint,bigint,bigint) from public,anon;
grant execute on function public.close_cash_register_with_purchases(uuid,bigint,bigint,bigint,text,bigint,bigint,bigint) to authenticated;


-- Impede que uma abertura vencida autorize operações no expediente seguinte.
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
  if not found or v_session.closed_at is not null
    or v_session.business_date <> (now() at time zone 'America/Sao_Paulo')::date then
    raise exception 'É necessário ter um caixa aberto hoje para registrar pagamentos.';
  end if;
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
  if (select auth.uid()) is null then raise exception 'É necessário entrar com uma conta autorizada.'; end if;
  if not (private.is_active_admin() or private.has_staff_role('SALON')) then raise exception 'Acesso restrito à equipe do salão.'; end if;
  if p_payment_method is null or p_payment_method not in ('DINHEIRO', 'PIX', 'CARTAO') then raise exception 'Selecione uma forma de pagamento válida.'; end if;
  if length(coalesce(p_closing_note, '')) > 300 then raise exception 'Observação deve ter até 300 caracteres.'; end if;
  select status, table_id into v_status, v_table_id from public.dining_tabs where id = p_tab_id for update;
  if not found then raise exception 'Comanda não encontrada.'; end if;
  if v_status = 'CLOSED' then
    select id into v_job from public.print_jobs where dining_tab_id = p_tab_id and job_type = 'TAB_CLOSE';
    select paid_total_cents into v_total from public.dining_tabs where id = p_tab_id;
    return jsonb_build_object('tab_id',p_tab_id,'total_cents',coalesce(v_total,0),'already_closed',true,'print_job_id',v_job);
  end if;
  if not exists (
    select 1 from public.cash_register_sessions
    where user_id=(select auth.uid()) and closed_at is null
      and business_date=(now() at time zone 'America/Sao_Paulo')::date
  ) then raise exception 'Abra o caixa de hoje antes de receber pagamentos e fechar a comanda.'; end if;
  if exists (select 1 from public.orders where dining_tab_id=p_tab_id
    and status in ('RECEBIDO'::public.order_status,'AGUARDANDO_APROVACAO'::public.order_status)) then
    raise exception 'Há pedidos aguardando aceite ou recusa. Resolva-os antes de fechar a conta.';
  end if;
  select coalesce(sum(total_cents),0) into v_total from public.orders
    where dining_tab_id=p_tab_id and status<>'CANCELADO'::public.order_status;
  select table_number into v_table_number from public.restaurant_tables where id=v_table_id;
  update public.dining_tabs set status='CLOSED',closed_by=(select auth.uid()),closed_at=now(),
    closing_note=nullif(trim(coalesce(p_closing_note,'')),''),
    payment_method=p_payment_method,paid_total_cents=v_total where id=p_tab_id;
  update public.orders set status='ENTREGUE'
    where dining_tab_id=p_tab_id and status in ('APROVADO'::public.order_status,
      'ENVIADO_IMPRESSAO'::public.order_status,'IMPRESSO'::public.order_status,
      'FALHA_IMPRESSAO'::public.order_status);
  insert into public.print_jobs(job_type,dining_tab_id,status,attempt_count,next_attempt_at)
  values('TAB_CLOSE',p_tab_id,'PENDENTE',0,now())
  on conflict (dining_tab_id) where job_type='TAB_CLOSE' do nothing returning id into v_job;
  if v_job is null then select id into v_job from public.print_jobs where dining_tab_id=p_tab_id and job_type='TAB_CLOSE'; end if;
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
  if not exists (select 1 from public.cash_register_sessions
    where user_id=(select auth.uid()) and closed_at is null
      and business_date=(now() at time zone 'America/Sao_Paulo')::date) then
    raise exception 'Abra o caixa de hoje antes de marcar o pedido como entregue ou retirado.';
  end if;
  update public.orders set status='ENTREGUE',paid_by=(select auth.uid()),paid_at=now(),
    paid_payment_method=case upper(coalesce(payment_method,'')) when 'CASH' then 'CASH'
      when 'DINHEIRO' then 'CASH' when 'PIX' then 'PIX' when 'CARD' then 'CARD'
      when 'CARTAO' then 'CARD' when 'CARTÃO' then 'CARD' else null end
  where id=p_order_id;
 else raise exception 'Ação inválida.';
 end if;
 return true;
end; $$;
revoke all on function public.set_delivery_order_action(uuid,text,text) from public,anon;
grant execute on function public.set_delivery_order_action(uuid,text,text) to authenticated;


-- Desativa os endpoints legados de fechamento para impedir que uma chamada
-- direta contorne a regra de mesmo dia. A interface usa a função nova acima.
revoke all on function public.close_cash_register(uuid,bigint,text) from public,anon,authenticated;
revoke all on function public.close_cash_register_v2(uuid,bigint,text) from public,anon,authenticated;
revoke all on function public.close_cash_register_v2(uuid,bigint,bigint,bigint,text) from public,anon,authenticated;

commit;
