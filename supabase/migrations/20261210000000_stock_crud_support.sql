-- Kabo — stock CRUD database support
-- ---------------------------------------------------------------
-- Prepares the stock tables (products + the stock_movements ledger) for
-- the stock API endpoints. Adds what the CRUD operations need beyond
-- what already exists:
--
--   R  product_stock_history — movement history with a running balance
--   U  guard_product_update — non-owners cannot touch prices, barcode
--      or the active flag (they sell and take in stock, that's all)
--   D  delete_product — guarded hard delete; products with ledger
--      history must be archived instead
--
-- Existing operations covered by earlier migrations:
--   C  record_stock_movement() (intake), create_sale() (sale movements)
--   C  insert into products (any member, e.g. new barcode at intake)
--   R  product_stock view, stock_balance()
--   U  record_stock_movement() adjustment (owner-only correction)
--   U  products PATCH for name/unit/reorder_level (members)

-- ----------------------------------------------------------------
-- 1. R — movement history with running balance
-- ----------------------------------------------------------------
-- One row per ledger entry plus what was on hand after it, so the app
-- can answer "why is stock at X?" — the audit view behind the
-- stock-movement CRUD.
create or replace view public.product_stock_history
with (security_invoker = true) as
select
  sm.id,
  sm.shop_id,
  sm.product_id,
  p.name as product_name,
  sm.movement_type,
  sm.quantity,
  sm.unit_cost,
  sm.note,
  sm.sale_id,
  sm.created_by,
  sm.created_at,
  sum(sm.quantity) over (
    partition by sm.product_id
    order by sm.created_at, sm.id
  )::numeric(12,3) as running_on_hand
from public.stock_movements sm
join public.products p on p.id = sm.product_id;

comment on view public.product_stock_history is
  'Append-only stock ledger with a derived running balance per product.';

-- ----------------------------------------------------------------
-- 2. U — product update guard
-- ----------------------------------------------------------------
-- RLS alone lets any member update any product column. The scope
-- gives attendants "sales and stock intake only", so money and
-- catalogue-integrity fields are owner-only:
--   owner-only:  selling_price, cost_price, barcode, is_active
--   members:     name, unit, reorder_level
-- Service-role and other non-JWT callers (Edge Functions, migrations)
-- are trusted and unaffected.
create or replace function public.guard_product_update()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  v_uid uuid := (select auth.uid());
  v_role public.shop_role;
begin
  if v_uid is null then
    return new;  -- trusted server-side caller
  end if;

  select m.role into v_role
  from public.members m
  where m.shop_id = old.shop_id and m.user_id = v_uid;

  if v_role is distinct from 'owner' then
    if new.selling_price is distinct from old.selling_price
       or new.cost_price is distinct from old.cost_price
       or new.barcode is distinct from old.barcode
       or new.is_active is distinct from old.is_active
       or new.shop_id is distinct from old.shop_id then
      raise exception
        'only shop owners can change product prices, barcode or active status';
    end if;
  end if;
  return new;
end;
$$;

drop trigger if exists products_guard_update on public.products;
create trigger products_guard_update
  before update on public.products
  for each row execute function public.guard_product_update();

-- ----------------------------------------------------------------
-- 3. D — guarded product delete
-- ----------------------------------------------------------------
-- The ledger is append-only, so a product that has ever been bought or
-- sold can never be hard-deleted (its movements would go with it).
-- Those must be archived (is_active = false). This function makes the
-- rule explicit and returns a clear error instead of a cascade failure.
create or replace function public.delete_product(p_product_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid uuid := (select auth.uid());
  v_role public.shop_role;
  v_product public.products;
  v_movements bigint;
begin
  select * into v_product
  from public.products
  where id = p_product_id;
  if not found then
    raise exception 'product not found';
  end if;

  select m.role into v_role
  from public.members m
  where m.shop_id = v_product.shop_id and m.user_id = v_uid;
  if v_uid is not null and v_role is distinct from 'owner' then
    raise exception 'only shop owners can delete products';
  end if;

  select count(*) into v_movements
  from public.stock_movements sm
  where sm.product_id = p_product_id;

  if v_movements > 0 then
    raise exception
      'product has % stock movement(s); archive it (is_active = false) instead of deleting',
      v_movements;
  end if;

  delete from public.products where id = p_product_id;

  return jsonb_build_object(
    'deleted', true,
    'product_id', p_product_id
  );
end;
$$;

revoke execute on function public.delete_product(uuid) from public, anon;
grant execute on function public.delete_product(uuid) to authenticated, service_role;
