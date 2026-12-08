-- Kabo — row-level security
-- ---------------------------------------------------------------
-- Every table is scoped to a shop through membership. Helper functions
-- are SECURITY DEFINER so policies can consult public.members without
-- tripping members' own RLS.

-- ----------------------------------------------------------------
-- 1. Helper functions
-- ----------------------------------------------------------------
create or replace function public.is_member_of(p_shop_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1 from public.members m
    where m.shop_id = p_shop_id
      and m.user_id = (select auth.uid())
  );
$$;

create or replace function public.is_owner_of(p_shop_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1 from public.members m
    where m.shop_id = p_shop_id
      and m.user_id = (select auth.uid())
      and m.role = 'owner'
  );
$$;

revoke execute on function public.is_member_of(uuid) from public, anon;
revoke execute on function public.is_owner_of(uuid) from public, anon;
grant execute on function public.is_member_of(uuid) to authenticated, service_role;
grant execute on function public.is_owner_of(uuid) to authenticated, service_role;

-- ----------------------------------------------------------------
-- 2. Shops
-- ----------------------------------------------------------------
alter table public.shops enable row level security;

drop policy if exists "shops_select_members" on public.shops;
create policy "shops_select_members"
  on public.shops for select
  to authenticated
  using (public.is_member_of(id));

drop policy if exists "shops_update_owner" on public.shops;
create policy "shops_update_owner"
  on public.shops for update
  to authenticated
  using (public.is_owner_of(id))
  with check (public.is_owner_of(id));

drop policy if exists "shops_delete_owner" on public.shops;
create policy "shops_delete_owner"
  on public.shops for delete
  to authenticated
  using (public.is_owner_of(id));

-- Note: shops are created through create_shop() so the owner membership
-- is written in the same transaction; there is no direct insert policy.

-- ----------------------------------------------------------------
-- 3. Members
-- ----------------------------------------------------------------
alter table public.members enable row level security;

drop policy if exists "members_select_same_shop" on public.members;
create policy "members_select_same_shop"
  on public.members for select
  to authenticated
  using (user_id = (select auth.uid()) or public.is_member_of(shop_id));

drop policy if exists "members_insert_owner" on public.members;
create policy "members_insert_owner"
  on public.members for insert
  to authenticated
  with check (public.is_owner_of(shop_id));

drop policy if exists "members_update_owner" on public.members;
create policy "members_update_owner"
  on public.members for update
  to authenticated
  using (public.is_owner_of(shop_id))
  with check (public.is_owner_of(shop_id));

drop policy if exists "members_delete_owner" on public.members;
create policy "members_delete_owner"
  on public.members for delete
  to authenticated
  using (public.is_owner_of(shop_id) or user_id = (select auth.uid()));

-- ----------------------------------------------------------------
-- 4. Products
-- ----------------------------------------------------------------
alter table public.products enable row level security;

drop policy if exists "products_select_members" on public.products;
create policy "products_select_members"
  on public.products for select
  to authenticated
  using (public.is_member_of(shop_id));

drop policy if exists "products_insert_members" on public.products;
create policy "products_insert_members"
  on public.products for insert
  to authenticated
  with check (public.is_member_of(shop_id));

drop policy if exists "products_update_members" on public.products;
create policy "products_update_members"
  on public.products for update
  to authenticated
  using (public.is_member_of(shop_id))
  with check (public.is_member_of(shop_id));

drop policy if exists "products_delete_owner" on public.products;
create policy "products_delete_owner"
  on public.products for delete
  to authenticated
  using (public.is_owner_of(shop_id));

-- ----------------------------------------------------------------
-- 5. Stock movements (append-only; written via functions)
-- ----------------------------------------------------------------
alter table public.stock_movements enable row level security;

drop policy if exists "stock_movements_select_members" on public.stock_movements;
create policy "stock_movements_select_members"
  on public.stock_movements for select
  to authenticated
  using (public.is_member_of(shop_id));

-- No write policies for clients: movements are written by
-- record_stock_movement() and create_sale() (SECURITY DEFINER).
-- The two "rejected" policies make every edit *attempt* reach the
-- append-only trigger so callers get a clear error instead of a
-- silent zero-row update from default-deny RLS.
drop policy if exists "stock_movements_update_rejected" on public.stock_movements;
create policy "stock_movements_update_rejected"
  on public.stock_movements for update
  to authenticated
  using (true);

drop policy if exists "stock_movements_delete_rejected" on public.stock_movements;
create policy "stock_movements_delete_rejected"
  on public.stock_movements for delete
  to authenticated
  using (true);

-- ----------------------------------------------------------------
-- 6. Sales, sale items, payments (written via create_sale)
-- ----------------------------------------------------------------
alter table public.sales enable row level security;

drop policy if exists "sales_select_members" on public.sales;
create policy "sales_select_members"
  on public.sales for select
  to authenticated
  using (public.is_member_of(shop_id));

drop policy if exists "sales_update_members" on public.sales;
create policy "sales_update_members"
  on public.sales for update
  to authenticated
  using (public.is_member_of(shop_id))
  with check (public.is_member_of(shop_id));

alter table public.sale_items enable row level security;

drop policy if exists "sale_items_select_members" on public.sale_items;
create policy "sale_items_select_members"
  on public.sale_items for select
  to authenticated
  using (public.is_member_of(shop_id));

alter table public.payments enable row level security;

drop policy if exists "payments_select_members" on public.payments;
create policy "payments_select_members"
  on public.payments for select
  to authenticated
  using (public.is_member_of(shop_id));

drop policy if exists "payments_update_members" on public.payments;
create policy "payments_update_members"
  on public.payments for update
  to authenticated
  using (public.is_member_of(shop_id))
  with check (public.is_member_of(shop_id));

-- ----------------------------------------------------------------
-- 7. Expenses
-- ----------------------------------------------------------------
alter table public.expenses enable row level security;

drop policy if exists "expenses_select_members" on public.expenses;
create policy "expenses_select_members"
  on public.expenses for select
  to authenticated
  using (public.is_member_of(shop_id));

drop policy if exists "expenses_insert_members" on public.expenses;
create policy "expenses_insert_members"
  on public.expenses for insert
  to authenticated
  with check (public.is_member_of(shop_id));

drop policy if exists "expenses_update_members" on public.expenses;
create policy "expenses_update_members"
  on public.expenses for update
  to authenticated
  using (public.is_member_of(shop_id))
  with check (public.is_member_of(shop_id));

drop policy if exists "expenses_delete_owner" on public.expenses;
create policy "expenses_delete_owner"
  on public.expenses for delete
  to authenticated
  using (public.is_owner_of(shop_id));
