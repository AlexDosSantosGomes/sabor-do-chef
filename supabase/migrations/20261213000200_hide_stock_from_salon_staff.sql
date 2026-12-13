-- Impede que o perfil SALON leia diretamente as quantidades de estoque.
-- O pedido do salão passa a receber somente disponibilidade booleana via RPC.
drop policy if exists products_restrict_salon_stock_read on public.products;
create policy products_restrict_salon_stock_read
on public.products as restrictive
for select to authenticated
using (not private.has_staff_role('SALON') or private.is_active_admin());

create or replace function public.get_salon_order_menu()
returns jsonb
language plpgsql
stable
security definer
set search_path=public,private,pg_temp
as $$
begin
 if (select auth.uid()) is null
    or not (private.is_active_admin() or private.has_staff_role('SALON')) then
  raise exception 'Acesso restrito à equipe do salão.';
 end if;
 return jsonb_build_object(
  'products',coalesce((
   select jsonb_agg(jsonb_build_object(
    'id',p.id,'name',p.name,'description',p.description,'price_cents',p.price_cents,
    'photo_url',p.photo_url,'category_id',p.category_id,'available',(p.active=true and p.stock_quantity>0)
   ) order by p.name)
   from public.products p where p.active=true and p.stock_quantity>0
  ),'[]'::jsonb),
  'categories',coalesce((
   select jsonb_agg(jsonb_build_object('id',c.id,'name',c.name,'sort_order',c.sort_order) order by c.sort_order)
   from public.categories c where c.active=true
  ),'[]'::jsonb),
  'accompaniments',coalesce((
   select jsonb_agg(jsonb_build_object('id',a.id,'product_id',a.product_id,'name',a.name,'sort_order',a.sort_order) order by a.sort_order)
   from public.product_accompaniments a where a.active=true
  ),'[]'::jsonb)
 );
end;
$$;
revoke all on function public.get_salon_order_menu() from public,anon;
grant execute on function public.get_salon_order_menu() to authenticated;
