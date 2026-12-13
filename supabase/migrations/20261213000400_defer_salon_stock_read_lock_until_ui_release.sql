-- Mantém a versão publicada do pedido do salão funcionando até a publicação
-- do portal atualizado, que consulta get_salon_order_menu() sem expor quantidades.
-- A política restritiva será ativada em uma migration de release após o frontend.
drop policy if exists products_restrict_salon_stock_read on public.products;
