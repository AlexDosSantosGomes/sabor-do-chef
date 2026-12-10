-- Controle automático de embalagens para quentinhas de entrega e retirada.
-- Salão não consome embalagem automaticamente; venda avulsa continua sendo um item normal de R$ 1,00.

create or replace function public.sync_queninha_packaging_stock()
returns trigger
language plpgsql
set search_path = public, pg_temp
as $$
declare
  v_order_type public.order_type;
  v_order_status public.order_status;
  v_packaging_id uuid;
  v_is_quentinha boolean;
begin
  -- Em edição/exclusão, devolve a embalagem da linha anterior enquanto o pedido
  -- ainda não estiver cancelado (cancelamento já devolve tudo pelo gatilho do pedido).
  if tg_op in ('UPDATE', 'DELETE') then
    select order_type, status
      into v_order_type, v_order_status
      from public.orders
     where id = old.order_id;

    if found
       and v_order_type in ('DELIVERY'::public.order_type, 'PICKUP'::public.order_type)
       and v_order_status <> 'CANCELADO'::public.order_status then
      select exists (
        select 1
          from public.products p
          join public.categories c on c.id = p.category_id
         where p.id = old.product_id
           and lower(trim(c.name)) in ('quentinha', 'quentinhas')
      ) into v_is_quentinha;

      if coalesce(v_is_quentinha, false) then
        select p.id
          into v_packaging_id
          from public.products p
          join public.categories c on c.id = p.category_id
         where lower(trim(p.name)) = 'embalagem'
           and lower(trim(c.name)) in ('porções', 'porcoes')
         order by p.created_at, p.id
         limit 1
         for update of p;

        if found then
          update public.products
             set stock_quantity = stock_quantity + old.quantity,
                 updated_at = now()
           where id = v_packaging_id;
        end if;
      end if;
    end if;

    if tg_op = 'DELETE' then
      return old;
    end if;
  end if;

  -- Nova linha (ou nova versão da linha após edição): consome uma embalagem
  -- por unidade de quentinha somente em entrega/retirada.
  select order_type, status
    into v_order_type, v_order_status
    from public.orders
   where id = new.order_id;

  if found
     and v_order_type in ('DELIVERY'::public.order_type, 'PICKUP'::public.order_type)
     and v_order_status <> 'CANCELADO'::public.order_status then
    select exists (
      select 1
        from public.products p
        join public.categories c on c.id = p.category_id
       where p.id = new.product_id
         and lower(trim(c.name)) in ('quentinha', 'quentinhas')
    ) into v_is_quentinha;

    if coalesce(v_is_quentinha, false) then
      select p.id
        into v_packaging_id
        from public.products p
        join public.categories c on c.id = p.category_id
       where lower(trim(p.name)) = 'embalagem'
         and lower(trim(c.name)) in ('porções', 'porcoes')
       order by p.created_at, p.id
       limit 1
       for update of p;

      if not found then
        raise exception 'Cadastre o produto Embalagem na categoria Porções para controlar o estoque das quentinhas.';
      end if;

      update public.products
         set stock_quantity = stock_quantity - new.quantity,
             updated_at = now()
       where id = v_packaging_id
         and stock_quantity >= new.quantity;

      if not found then
        raise exception 'Estoque insuficiente de embalagens. Atualize o estoque antes de registrar quentinhas.';
      end if;
    end if;
  end if;

  return new;
end;
$$;

drop trigger if exists order_items_sync_queninha_packaging on public.order_items;
create trigger order_items_sync_queninha_packaging
after insert or update or delete on public.order_items
for each row execute function public.sync_queninha_packaging_stock();

create or replace function public.restore_queninha_packaging_on_order_exit()
returns trigger
language plpgsql
set search_path = public, pg_temp
as $$
declare
  v_order_id uuid;
  v_order_type public.order_type;
  v_order_status public.order_status;
  v_packaging_id uuid;
  v_quantity integer;
begin
  if tg_op = 'UPDATE' then
    if old.status = 'CANCELADO'::public.order_status
       or new.status <> 'CANCELADO'::public.order_status then
      return new;
    end if;
    v_order_id := new.id;
    v_order_type := new.order_type;
    v_order_status := new.status;
  else
    v_order_id := old.id;
    v_order_type := old.order_type;
    v_order_status := old.status;
  end if;

  if v_order_type not in ('DELIVERY'::public.order_type, 'PICKUP'::public.order_type)
     or v_order_status = 'CANCELADO'::public.order_status and tg_op = 'DELETE' then
    if tg_op = 'UPDATE' then return new; else return old; end if;
  end if;

  select coalesce(sum(oi.quantity), 0)::integer
    into v_quantity
    from public.order_items oi
    join public.products p on p.id = oi.product_id
    join public.categories c on c.id = p.category_id
   where oi.order_id = v_order_id
     and lower(trim(c.name)) in ('quentinha', 'quentinhas');

  if v_quantity > 0 then
    select p.id
      into v_packaging_id
      from public.products p
      join public.categories c on c.id = p.category_id
     where lower(trim(p.name)) = 'embalagem'
       and lower(trim(c.name)) in ('porções', 'porcoes')
     order by p.created_at, p.id
     limit 1
     for update of p;

    if found then
      update public.products
         set stock_quantity = stock_quantity + v_quantity,
             updated_at = now()
       where id = v_packaging_id;
    end if;
  end if;

  if tg_op = 'UPDATE' then return new; else return old; end if;
end;
$$;

drop trigger if exists orders_restore_queninha_packaging_cancel on public.orders;
create trigger orders_restore_queninha_packaging_cancel
after update of status on public.orders
for each row
when (old.status is distinct from new.status and new.status = 'CANCELADO'::public.order_status)
execute function public.restore_queninha_packaging_on_order_exit();

drop trigger if exists orders_restore_queninha_packaging_delete on public.orders;
create trigger orders_restore_queninha_packaging_delete
before delete on public.orders
for each row execute function public.restore_queninha_packaging_on_order_exit();

-- Ao repor o estoque da embalagem de zero para positivo, reativa o produto
-- para que também possa ser vendido avulso por R$ 1,00.
create or replace function public.activate_packaging_after_restock()
returns trigger
language plpgsql
set search_path = public, pg_temp
as $$
begin
  if old.stock_quantity = 0 and new.stock_quantity > 0
     and lower(trim(new.name)) = 'embalagem'
     and exists (
       select 1 from public.categories c
        where c.id = new.category_id
          and lower(trim(c.name)) in ('porções', 'porcoes')
     ) then
    new.active := true;
  end if;
  return new;
end;
$$;

drop trigger if exists zz_activate_packaging_after_restock on public.products;
create trigger zz_activate_packaging_after_restock
before update of stock_quantity on public.products
for each row execute function public.activate_packaging_after_restock();
