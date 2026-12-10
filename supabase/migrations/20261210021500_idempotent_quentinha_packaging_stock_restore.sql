create table if not exists public.quentinha_packaging_stock_ledger (
  order_item_id uuid primary key,
  order_id uuid not null,
  quantity integer not null check (quantity > 0),
  restored_at timestamptz,
  created_at timestamptz not null default now()
);
alter table public.quentinha_packaging_stock_ledger enable row level security;
revoke all on public.quentinha_packaging_stock_ledger from anon, authenticated, public;

create or replace function public.sync_quentinha_packaging_stock()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_order_type public.order_type;
  v_order_status public.order_status;
  v_packaging_id uuid;
  v_is_quentinha boolean := false;
  v_should_consume boolean := false;
  v_quantity integer;
begin
  select p.id into v_packaging_id
  from public.products p
  join public.categories c on c.id = p.category_id
  where lower(trim(p.name)) = 'embalagem'
    and lower(trim(c.name)) in ('porções','porcoes')
  order by p.created_at, p.id limit 1 for update of p;

  if v_packaging_id is null then
    raise exception 'Produto Embalagem não encontrado na categoria Porções.';
  end if;

  if tg_op in ('UPDATE','DELETE') then
    select l.quantity into v_quantity
    from public.quentinha_packaging_stock_ledger l
    where l.order_item_id = old.id and l.restored_at is null
    for update;

    if found then
      update public.products set stock_quantity = stock_quantity + v_quantity, updated_at = now()
      where id = v_packaging_id;
      update public.quentinha_packaging_stock_ledger set restored_at = now()
      where order_item_id = old.id and restored_at is null;
    end if;

    if tg_op = 'DELETE' then return old; end if;
  end if;

  select o.order_type, o.status into v_order_type, v_order_status
  from public.orders o where o.id = new.order_id;

  if not found or v_order_status = 'CANCELADO'::public.order_status then return new; end if;

  if new.product_id = v_packaging_id then
    v_should_consume := true;
  elsif v_order_type in ('DELIVERY'::public.order_type, 'PICKUP'::public.order_type) then
    select exists (
      select 1 from public.products p join public.categories c on c.id = p.category_id
      where p.id = new.product_id and lower(trim(c.name)) = 'quentinha'
    ) into v_is_quentinha;
    v_should_consume := coalesce(v_is_quentinha, false);
  end if;

  if v_should_consume then
    update public.products set stock_quantity = stock_quantity - new.quantity, updated_at = now()
    where id = v_packaging_id and stock_quantity >= new.quantity;
    if not found then raise exception 'Estoque insuficiente de embalagens.'; end if;

    insert into public.quentinha_packaging_stock_ledger(order_item_id, order_id, quantity, restored_at)
    values (new.id, new.order_id, new.quantity, null)
    on conflict (order_item_id) do update
      set order_id = excluded.order_id, quantity = excluded.quantity, restored_at = null;
  end if;
  return new;
end;
$$;

create or replace function public.restore_quentinha_packaging_on_order_exit()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_packaging_id uuid;
  v_quantity integer;
begin
  if tg_op = 'UPDATE' and (
    old.status = 'CANCELADO'::public.order_status
    or new.status <> 'CANCELADO'::public.order_status
  ) then return new; end if;

  select p.id into v_packaging_id
  from public.products p join public.categories c on c.id = p.category_id
  where lower(trim(p.name)) = 'embalagem'
    and lower(trim(c.name)) in ('porções','porcoes')
  order by p.created_at, p.id limit 1 for update of p;

  if v_packaging_id is null then raise exception 'Produto Embalagem não encontrado na categoria Porções.'; end if;

  if tg_op = 'UPDATE' then
    select coalesce(sum(l.quantity),0)::integer into v_quantity
    from public.quentinha_packaging_stock_ledger l
    where l.order_id = new.id and l.restored_at is null;
    update public.products set stock_quantity = stock_quantity + v_quantity, updated_at = now()
    where id = v_packaging_id;
    update public.quentinha_packaging_stock_ledger set restored_at = now()
    where order_id = new.id and restored_at is null;
    return new;
  else
    select coalesce(sum(l.quantity),0)::integer into v_quantity
    from public.quentinha_packaging_stock_ledger l
    where l.order_id = old.id and l.restored_at is null;
    update public.products set stock_quantity = stock_quantity + v_quantity, updated_at = now()
    where id = v_packaging_id;
    update public.quentinha_packaging_stock_ledger set restored_at = now()
    where order_id = old.id and restored_at is null;
    return old;
  end if;
end;
$$;
