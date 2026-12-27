begin;

-- O relatório de caixa deve listar somente sessões efetivamente fechadas
-- dentro da data selecionada, mesmo que tenham sido abertas no dia anterior.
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

  select coalesce(jsonb_agg(to_jsonb(x) order by x.closed_at desc),'[]'::jsonb)
    into v_result
  from (
    select s.id,s.role,s.opened_at,s.opening_cash_cents,s.closed_at,s.closed_by,
      s.cash_sales_cents,s.pix_sales_cents,s.card_sales_cents,s.other_sales_cents,
      s.total_sales_cents,s.paid_order_count,s.expected_cash_cents,s.counted_cash_cents,
      s.expected_total_received_cents,s.counted_total_received_cents,s.total_received_difference_cents,
      s.counted_cash_received_cents,s.counted_pix_received_cents,s.counted_card_received_cents,
      s.counted_methods_total_cents,s.methods_total_difference_cents,
      s.difference_cents,s.close_status,s.closing_note,
      s.day_purchases_cents,s.cashbox_purchases_cents,s.cash_left_for_next_day_cents,
      coalesce(nullif(open_user.raw_user_meta_data->>'display_name',''),
        nullif(open_admin.display_name,''),open_user.email,s.user_id::text) as opened_by_name,
      open_user.email as opened_by_email,
      coalesce(nullif(close_user.raw_user_meta_data->>'display_name',''),
        nullif(close_admin.display_name,''),close_user.email,close_user.id::text) as closed_by_name,
      close_user.email as closed_by_email
    from public.cash_register_sessions s
    left join auth.users open_user on open_user.id=s.user_id
    left join public.admin_profiles open_admin on open_admin.user_id=s.user_id
    left join auth.users close_user on close_user.id=s.closed_by
    left join public.admin_profiles close_admin on close_admin.user_id=s.closed_by
    where s.closed_at is not null
      and coalesce(s.close_status,'') <> 'EXPIRADO'
      and s.closed_at >= (p_start_date::timestamp at time zone 'America/Sao_Paulo')
      and s.closed_at < ((p_end_date+1)::timestamp at time zone 'America/Sao_Paulo')
    order by s.closed_at desc
    limit 500
  ) x;
  return v_result;
end;
$$;

revoke all on function public.get_cash_register_audit(date,date) from public,anon;
grant execute on function public.get_cash_register_audit(date,date) to authenticated;

commit;
