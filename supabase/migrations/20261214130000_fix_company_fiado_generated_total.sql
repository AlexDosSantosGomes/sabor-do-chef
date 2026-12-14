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

  -- total_cents é uma coluna GENERATED ALWAYS; o PostgreSQL calcula quantity * unit_price_cents.
  insert into public.company_consumptions(
    company_id,employee_id,quantity,unit_price_cents,notes,created_by,order_id
  ) values (
    p_company_id,p_employee_id,v_meals,1500,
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