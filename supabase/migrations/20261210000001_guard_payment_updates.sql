-- Kabo — fix: lock down payment record updates
-- ---------------------------------------------------------------
-- The payments RLS policy lets any shop member update a payment row,
-- which would allow changing the amount already recorded for a sale.
-- Like sales (see guard_sales_update), a payment is written once by
-- create_sale() and afterwards only its M-Pesa reference may be typed
-- in or corrected.

create or replace function public.guard_payments_update()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if new.id is distinct from old.id
     or new.sale_id is distinct from old.sale_id
     or new.shop_id is distinct from old.shop_id
     or new.method is distinct from old.method
     or new.amount is distinct from old.amount
     or new.paid_at is distinct from old.paid_at then
    raise exception 'only the reference can be updated on a payment';
  end if;
  return new;
end;
$$;

drop trigger if exists payments_guard_update on public.payments;
create trigger payments_guard_update
  before update on public.payments
  for each row execute function public.guard_payments_update();
