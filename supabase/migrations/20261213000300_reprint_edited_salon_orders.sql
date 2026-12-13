-- Reimprime a comanda após uma alteração real nos dados do pedido do salão.
create or replace function public.requeue_salon_order_after_edit()
returns trigger
language plpgsql
security definer
set search_path=public,pg_temp
as $$
begin
 if new.order_type='SALAO'::public.order_type
    and (
      old.total_cents is distinct from new.total_cents
      or old.customer_name is distinct from new.customer_name
      or old.customer_notes is distinct from new.customer_notes
    ) then
  delete from public.print_jobs where order_id=new.id;
  insert into public.print_jobs(order_id,status)
  values(new.id,'PENDENTE'::public.print_status);
 end if;
 return new;
end;
$$;
revoke all on function public.requeue_salon_order_after_edit() from public,anon,authenticated;
drop trigger if exists orders_requeue_salon_print_after_edit on public.orders;
create trigger orders_requeue_salon_print_after_edit
after update of total_cents,customer_name,customer_notes on public.orders
for each row execute function public.requeue_salon_order_after_edit();
