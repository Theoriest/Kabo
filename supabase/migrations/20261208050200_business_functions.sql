-- Kabo — business functions
-- ---------------------------------------------------------------
-- All writes that must stay consistent across tables go through these
-- SECURITY DEFINER functions: each call is one atomic database
-- transaction (project scope: "each sale is a single database
-- transaction that writes the sale and deducts stock").
--
-- Exposed to the app as PostgREST RPCs: POST /rest/v1/rpc/<name>

-- ----------------------------------------------------------------
-- 1. Stock balance and product_stock view
-- ----------------------------------------------------------------
create or replace function public.stock_balance(p_product_id uuid)
returns numeric
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce(sum(sm.quantity), 0)
  from public.stock_movements sm
  where sm.product_id = p_product_id;
$$;

revoke execute on function public.stock_balance(uuid) from public, anon;
grant execute on function public.stock_balance(uuid) to authenticated, service_role;

-- Products with their derived stock level (balance is never stored).
create or replace view public.product_stock
with (security_invoker = true) as
select
  p.id,
  p.shop_id,
  p.barcode,
  p.name,
  p.unit,
  p.cost_price,
  p.selling_price,
  p.reorder_level,
  p.is_active,
  coalesce(sum(sm.quantity), 0)::numeric(12,3) as on_hand,
  (coalesce(sum(sm.quantity), 0) <= p.reorder_level) as low_stock,
  p.created_at,
  p.updated_at
from public.products p
left join public.stock_movements sm on sm.product_id = p.id
group by p.id;

-- ----------------------------------------------------------------
-- 2. create_shop — shop + owner membership in one transaction
-- ----------------------------------------------------------------
create or replace function public.create_shop(
  p_name text,
  p_owner_user_id uuid default null,
  p_phone text default null,
  p_kra_pin text default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid uuid := (select auth.uid());
  v_owner uuid;
  v_shop public.shops;
begin
  -- App calls: the caller becomes the owner (never someone else).
  -- Service-role calls (Edge Functions during signup): owner is explicit.
  if v_uid is null then
    if p_owner_user_id is null then
      raise exception 'p_owner_user_id is required for service-role calls';
    end if;
    v_owner := p_owner_user_id;
  else
    if p_owner_user_id is not null and p_owner_user_id <> v_uid then
      raise exception 'cannot create a shop on behalf of another user';
    end if;
    v_owner := v_uid;
  end if;

  if p_name is null or char_length(trim(p_name)) = 0 then
    raise exception 'shop name is required';
  end if;

  insert into public.shops (name, phone, kra_pin)
  values (trim(p_name), p_phone, p_kra_pin)
  returning * into v_shop;

  insert into public.members (shop_id, user_id, role)
  values (v_shop.id, v_owner, 'owner');

  return jsonb_build_object(
    'shop_id', v_shop.id,
    'name', v_shop.name,
    'role', 'owner'
  );
end;
$$;

revoke execute on function public.create_shop(text, uuid, text, text) from public, anon;
grant execute on function public.create_shop(text, uuid, text, text) to authenticated, service_role;

-- ----------------------------------------------------------------
-- 3. record_stock_movement — intake and adjustments
-- ----------------------------------------------------------------
create or replace function public.record_stock_movement(
  p_shop_id uuid,
  p_product_id uuid,
  p_movement_type text,
  p_quantity numeric,
  p_unit_cost numeric default null,
  p_note text default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid uuid := (select auth.uid());
  v_role public.shop_role;
  v_product public.products;
  v_movement_id uuid;
  v_balance numeric;
begin
  select m.role into v_role
  from public.members m
  where m.shop_id = p_shop_id and m.user_id = v_uid;
  if v_role is null then
    raise exception 'not a member of this shop';
  end if;

  if p_movement_type not in ('intake', 'adjustment') then
    raise exception 'movement_type must be intake or adjustment (sales go through create_sale)';
  end if;
  if p_movement_type = 'intake' and p_quantity <= 0 then
    raise exception 'intake quantity must be positive';
  end if;
  if p_movement_type = 'adjustment' and p_quantity = 0 then
    raise exception 'adjustment quantity must not be zero';
  end if;
  -- Only owners may adjust stock by hand (corrections, breakage).
  if p_movement_type = 'adjustment' and v_role <> 'owner' then
    raise exception 'only shop owners can adjust stock';
  end if;

  select * into v_product
  from public.products
  where id = p_product_id and shop_id = p_shop_id and is_active;
  if not found then
    raise exception 'product not found in this shop';
  end if;

  -- Never let manual adjustments drop stock below zero.
  if p_movement_type = 'adjustment' then
    v_balance := public.stock_balance(p_product_id);
    if v_balance + p_quantity < 0 then
      raise exception 'adjustment would make stock negative (on hand: %)', v_balance;
    end if;
  end if;

  insert into public.stock_movements
    (shop_id, product_id, movement_type, quantity, unit_cost, note, created_by)
  values (
    p_shop_id,
    p_product_id,
    p_movement_type::public.movement_type,
    p_quantity,
    coalesce(p_unit_cost, v_product.cost_price),
    p_note,
    v_uid
  )
  returning id into v_movement_id;

  return jsonb_build_object(
    'movement_id', v_movement_id,
    'product_id', p_product_id,
    'quantity', p_quantity,
    'on_hand', public.stock_balance(p_product_id)
  );
end;
$$;

revoke execute on function public.record_stock_movement(uuid, uuid, text, numeric, numeric, text) from public, anon;
grant execute on function public.record_stock_movement(uuid, uuid, text, numeric, numeric, text) to authenticated, service_role;

-- ----------------------------------------------------------------
-- 4. create_sale — the atomic sale transaction
-- ----------------------------------------------------------------
-- p_items: [{"product_id": "...", "quantity": 2, "unit_price": 50}, ...]
-- unit_price is optional (defaults to the product's selling_price).
-- p_client_uuid makes offline sync safe: replaying the same sale is a no-op.
create or replace function public.create_sale(
  p_shop_id uuid,
  p_items jsonb,
  p_payment_method text,
  p_mpesa_reference text default null,
  p_client_uuid uuid default null,
  p_sold_at timestamptz default now()
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid uuid := (select auth.uid());
  v_role public.shop_role;
  v_sale_id uuid;
  v_receipt bigint;
  v_total numeric(12,2) := 0;
  v_item jsonb;
  v_product public.products;
  v_qty numeric(12,3);
  v_price numeric(12,2);
  v_cost numeric(12,2);
  v_balance numeric;
  v_existing uuid;
  v_count integer := 0;
begin
  select m.role into v_role
  from public.members m
  where m.shop_id = p_shop_id and m.user_id = v_uid;
  if v_role is null then
    raise exception 'not a member of this shop';
  end if;

  if p_payment_method not in ('cash', 'mpesa', 'other') then
    raise exception 'payment_method must be cash, mpesa or other';
  end if;
  if p_items is null or jsonb_typeof(p_items) <> 'array'
     or jsonb_array_length(p_items) = 0 then
    raise exception 'p_items must be a non-empty JSON array';
  end if;

  -- Idempotency for offline sync: a replayed client_uuid returns the
  -- original sale instead of selling twice.
  if p_client_uuid is not null then
    select s.id into v_existing
    from public.sales s
    where s.client_uuid = p_client_uuid and s.shop_id = p_shop_id;
    if v_existing is not null then
      return jsonb_build_object(
        'sale_id', v_existing,
        'replayed', true
      );
    end if;
  end if;

  -- Lock the product rows so two tills cannot oversell the same stock.
  perform 1
  from public.products p
  where p.id in (
    select (elem ->> 'product_id')::uuid from jsonb_array_elements(p_items) elem
  )
  for update;

  -- Receipt numbers are sequential per shop.
  perform pg_advisory_xact_lock(hashtextextended('sale:' || p_shop_id::text, 0));
  select coalesce(max(s.receipt_number), 0) + 1
    into v_receipt
  from public.sales s
  where s.shop_id = p_shop_id;

  -- Validate every line and total it up.
  for v_item in select * from jsonb_array_elements(p_items) loop
    v_count := v_count + 1;
    v_qty := (v_item ->> 'quantity')::numeric;
    if v_qty is null or v_qty <= 0 then
      raise exception 'item %: quantity must be positive', v_count;
    end if;

    select * into v_product
    from public.products
    where id = (v_item ->> 'product_id')::uuid
      and shop_id = p_shop_id
      and is_active;
    if not found then
      raise exception 'item %: product not found in this shop', v_count;
    end if;

    v_price := coalesce((v_item ->> 'unit_price')::numeric, v_product.selling_price);
    if v_price < 0 then
      raise exception 'item %: unit_price must not be negative', v_count;
    end if;
    v_cost := v_product.cost_price;

    v_balance := public.stock_balance(v_product.id);
    if v_balance < v_qty then
      raise exception 'insufficient stock for % (on hand: %, requested: %)',
        v_product.name, v_balance, v_qty;
    end if;

    v_total := v_total + round(v_qty * v_price, 2);
  end loop;

  -- Everything checks out: write sale, items, ledger and payment.
  insert into public.sales
    (shop_id, receipt_number, sold_by, sold_at, total_amount, mpesa_reference, client_uuid)
  values
    (p_shop_id, v_receipt, v_uid, p_sold_at, v_total, p_mpesa_reference, p_client_uuid)
  returning id into v_sale_id;

  for v_item in select * from jsonb_array_elements(p_items) loop
    v_qty := (v_item ->> 'quantity')::numeric;

    select * into v_product
    from public.products
    where id = (v_item ->> 'product_id')::uuid and shop_id = p_shop_id;

    v_price := coalesce((v_item ->> 'unit_price')::numeric, v_product.selling_price);
    v_cost := v_product.cost_price;

    insert into public.sale_items
      (sale_id, shop_id, product_id, quantity, unit_price, unit_cost)
    values
      (v_sale_id, p_shop_id, v_product.id, v_qty, v_price, v_cost);

    insert into public.stock_movements
      (shop_id, product_id, movement_type, quantity, unit_cost, sale_id, created_by)
    values
      (p_shop_id, v_product.id, 'sale', -v_qty, v_cost, v_sale_id, v_uid);
  end loop;

  insert into public.payments (sale_id, shop_id, method, amount, reference)
  values (v_sale_id, p_shop_id, p_payment_method::public.payment_method, v_total, p_mpesa_reference);

  return jsonb_build_object(
    'sale_id', v_sale_id,
    'receipt_number', v_receipt,
    'total_amount', v_total,
    'items', v_count,
    'replayed', false
  );
end;
$$;

revoke execute on function public.create_sale(uuid, jsonb, text, text, uuid, timestamptz) from public, anon;
grant execute on function public.create_sale(uuid, jsonb, text, text, uuid, timestamptz) to authenticated, service_role;

-- ----------------------------------------------------------------
-- 5. pnl — profit & loss over a period (day/week/month reports)
-- ----------------------------------------------------------------
create or replace function public.pnl(
  p_shop_id uuid,
  p_from date,
  p_to date
)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_uid uuid := (select auth.uid());
  v_revenue numeric(12,2);
  v_cogs numeric(12,2);
  v_expenses numeric(12,2);
begin
  if not exists (
    select 1 from public.members m
    where m.shop_id = p_shop_id and m.user_id = v_uid
  ) then
    raise exception 'not a member of this shop';
  end if;

  select
    coalesce(sum(si.line_total), 0),
    coalesce(sum(round(si.quantity * si.unit_cost, 2)), 0)
  into v_revenue, v_cogs
  from public.sale_items si
  join public.sales s on s.id = si.sale_id
  where s.shop_id = p_shop_id
    and s.status = 'completed'
    and s.sold_at >= p_from::timestamptz
    and s.sold_at < (p_to + 1)::timestamptz;

  select coalesce(sum(e.amount), 0)
    into v_expenses
  from public.expenses e
  where e.shop_id = p_shop_id
    and e.incurred_on between p_from and p_to;

  return jsonb_build_object(
    'shop_id', p_shop_id,
    'from', p_from,
    'to', p_to,
    'revenue', v_revenue,
    'cogs', v_cogs,
    'gross_profit', v_revenue - v_cogs,
    'expenses', v_expenses,
    'net_profit', v_revenue - v_cogs - v_expenses
  );
end;
$$;

revoke execute on function public.pnl(uuid, date, date) from public, anon;
grant execute on function public.pnl(uuid, date, date) to authenticated, service_role;
