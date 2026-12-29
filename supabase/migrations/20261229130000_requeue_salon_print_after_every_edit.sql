-- Garante nova comanda após qualquer edição salva pelo editor do salão.
-- O RPC edit_salon_order atualiza customer_name, customer_notes e total_cents
-- mesmo quando algum desses valores permanece igual. A versão anterior só
-- enfileirava quando um desses campos mudava, ignorando alterações apenas nos
-- itens/observações quando o total final permanecia igual.
create or replace function public.requeue_salon_order_after_edit()
returns trigger
language plpgsql
security definer
set search_path=public,pg_temp
as $$
begin
  if new.order_type='SALAO'::public.order_type then
    -- Substitui a comanda pendente pela versão mais recente do pedido.
    delete from public.print_jobs
    where order_id=new.id
      and status in ('PENDENTE'::public.print_status, 'IMPRESSO'::public.print_status, 'FALHA'::public.print_status);

    insert into public.print_jobs(order_id,status)
    values(new.id,'PENDENTE'::public.print_status);
  end if;
  return new;
end;
$$;

revoke all on function public.requeue_salon_order_after_edit() from public,anon,authenticated;
