create or replace function public.delete_staff_order(p_order_id uuid)
returns boolean
language plpgsql
security definer
set search_path = public, private, pg_temp
as $$
declare
  v_order public.orders%rowtype;
begin
  if auth.uid() is null then
    raise exception 'É necessário entrar com uma conta autorizada.';
  end if;

  select * into v_order
  from public.orders
  where id = p_order_id
  for update;

  if not found then
    raise exception 'Pedido não encontrado.';
  end if;

  if v_order.order_type = 'SALAO'::public.order_type then
    if not (private.is_active_admin() or private.has_staff_role('SALON')) then
      raise exception 'Acesso restrito à equipe do salão.';
    end if;
  elsif v_order.order_type in ('DELIVERY'::public.order_type, 'PICKUP'::public.order_type) then
    if not (private.is_active_admin() or private.has_staff_role('DELIVERY')) then
      raise exception 'Acesso restrito à equipe de entrega.';
    end if;
  else
    raise exception 'Tipo de pedido não permitido.';
  end if;

  delete from public.print_jobs where order_id = p_order_id;
  delete from public.orders where id = p_order_id;
  return true;
end;
$$;

revoke all on function public.delete_staff_order(uuid) from public;
grant execute on function public.delete_staff_order(uuid) to authenticated;
