-- Permite pedidos de retirada sem telefone, preservando a validação de entrega.
-- A chamada continua passando pelo fluxo existente de estoque, acompanhamentos e impressão.
begin;

alter table public.orders
  drop constraint if exists order_destination_check;

alter table public.orders
  add constraint order_destination_check check (
    (
      order_type = 'SALAO'::public.order_type
      and table_id is not null
      and (customer_name is not null or dining_tab_id is not null)
    )
    or (
      order_type = 'DELIVERY'::public.order_type
      and table_id is null
      and customer_name is not null
      and customer_phone is not null
      and delivery_address is not null
    )
    or (
      order_type = 'PICKUP'::public.order_type
      and table_id is null
      and customer_name is not null
      and delivery_address is null
    )
  );

create or replace function public.create_customer_order(
  p_order_type text,
  p_customer_name text,
  p_customer_phone text,
  p_delivery_address text,
  p_payment_method text,
  p_needs_change boolean,
  p_change_for_cents integer,
  p_items jsonb,
  p_customer_notes text default null
) returns jsonb
language plpgsql
security definer
set search_path to 'public', 'pg_temp'
as $$
declare
  v_result jsonb;
  v_order_id uuid;
  v_phone_digits text;
  v_phone_missing boolean := false;
  v_phone_for_validation text;
begin
  if p_order_type not in ('DELIVERY', 'PICKUP') then
    raise exception 'Modalidade de recebimento inválida.';
  end if;

  if p_order_type = 'DELIVERY' then
    if length(trim(coalesce(p_delivery_address, ''))) < 8 or length(p_delivery_address) > 300 then
      raise exception 'Informe um endereço completo.';
    end if;
    return public.create_delivery_order(
      p_customer_name, p_customer_phone, p_delivery_address, p_payment_method,
      p_needs_change, p_change_for_cents, p_items, p_customer_notes
    );
  end if;

  if length(trim(coalesce(p_delivery_address, ''))) > 0 then
    raise exception 'Retirada não deve conter endereço de entrega.';
  end if;

  v_phone_digits := regexp_replace(coalesce(p_customer_phone, ''), '[^0-9]', '', 'g');
  if length(v_phone_digits) = 0 then
    v_phone_missing := true;
    -- Valor temporário apenas para reutilizar a validação existente de estoque/pedido.
    v_phone_for_validation := '11999999999';
  elsif length(v_phone_digits) between 10 and 13 then
    v_phone_for_validation := v_phone_digits;
  else
    raise exception 'Informe um telefone válido com DDD ou deixe o campo vazio.';
  end if;

  v_result := public.create_delivery_order(
    p_customer_name, v_phone_for_validation, 'RETIRADA NO LOCAL', p_payment_method,
    p_needs_change, p_change_for_cents, p_items, p_customer_notes
  );
  v_order_id := (v_result->>'order_id')::uuid;

  -- Retirada é aprovada automaticamente e segue para a fila de impressão existente.
  update public.orders
     set order_type = 'PICKUP',
         delivery_address = null,
         status = 'APROVADO',
         approved_at = now(),
         approved_by = null,
         customer_phone = case when v_phone_missing then null else v_phone_digits end
   where id = v_order_id;

  return v_result;
end;
$$;

revoke all on function public.create_customer_order(text,text,text,text,text,boolean,integer,jsonb,text)
  from public, anon, authenticated;
grant execute on function public.create_customer_order(text,text,text,text,text,boolean,integer,jsonb,text)
  to service_role;

commit;
