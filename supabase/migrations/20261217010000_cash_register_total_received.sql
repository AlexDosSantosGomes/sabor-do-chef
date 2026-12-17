-- Compara o total efetivamente recebido com o total dos pedidos pagos,
-- sem usar a forma de pagamento inicialmente informada como critério de conferência.
begin;

alter table public.cash_register_sessions
  add column if not exists expected_total_received_cents bigint,
  add column if not exists counted_total_received_cents bigint,
  add column if not exists total_received_difference_cents bigint;

alter table public.cash_register_sessions
  drop constraint if exists cash_register_close_fields_consistent;

alter table public.cash_register_sessions
  add constraint cash_register_close_fields_consistent check (
    (closed_at is null
      and counted_cash_cents is null and difference_cents is null
      and expected_total_received_cents is null
      and counted_total_received_cents is null
      and total_received_difference_cents is null)
    or
    (closed_at is not null and (
      (counted_cash_cents is not null and difference_cents is not null)
      or
      (expected_total_received_cents is not null
       and counted_total_received_cents is not null
       and total_received_difference_cents is not null)
    ))
  );

drop function if exists public.close_cash_register(uuid,bigint,text);

create function public.close_cash_register(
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
      'expected_total_received_cents',v_session.expected_total_received_cents,'counted_total_received_cents',v_session.counted_total_received_cents,
      'total_received_difference_cents',v_session.total_received_difference_cents,'close_status',v_session.close_status,'closed_at',v_session.closed_at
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
    'company_cash_received_cents',v_company_cash,'company_pix_received_cents',v_company_pix,
    'company_card_received_cents',v_company_card,'paid_order_count',v_count,
    'expected_total_received_cents',v_expected,'counted_total_received_cents',p_counted_total_received_cents,
    'total_received_difference_cents',v_difference,'close_status',v_status,
    'closing_note',nullif(trim(coalesce(p_closing_note,'')),'')
  ));

  return jsonb_build_object(
    'id',v_session.id,'opened_at',v_session.opened_at,'closed_at',v_closed_at,
    'opening_cash_cents',v_session.opening_cash_cents,'cash_sales_cents',v_cash,'pix_sales_cents',v_pix,
    'card_sales_cents',v_card,'other_sales_cents',v_other,'total_sales_cents',v_total,
    'company_cash_received_cents',v_company_cash,'company_pix_received_cents',v_company_pix,
    'company_card_received_cents',v_company_card,'paid_order_count',v_count,
    'expected_total_received_cents',v_expected,'counted_total_received_cents',p_counted_total_received_cents,
    'total_received_difference_cents',v_difference,'close_status',v_status
  );
end;
$function$;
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
      s.expected_total_received_cents,s.counted_total_received_cents,s.total_received_difference_cents,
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

commit;
