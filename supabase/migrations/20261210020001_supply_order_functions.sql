-- Kabo — supply order lifecycle functions
-- ---------------------------------------------------------------
-- create -> issue -> resolve (QR scan) -> accept | reject -> pay
-- All writes go through SECURITY DEFINER functions (one transaction
-- each), so the supplier's ledger, the receiver's intake and the
-- documents can never drift apart.

-- ----------------------------------------------------------------
-- 1. Helper: can the caller see this order?
-- ----------------------------------------------------------------
create or replace function public.can_see_supply_order(p_order_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1 from public.supply_orders so
    where so.id = p_order_id
      and (public.is_member_of(so.from_shop_id) or public.is_member_of(so.to_shop_id))
  );
$$;

revoke execute on function public.can_see_supply_order(uuid) from public, anon;
grant execute on function public.can_see_supply_order(uuid) to authenticated, service_role;

-- ----------------------------------------------------------------
-- 2. create_supply_order — draft invoice from the supplier's catalogue
-- ----------------------------------------------------------------
-- p_items: [{"product_id": "...", "quantity": 10, "unit_price": 150}, ...]
-- unit_price defaults to the product's selling price (what the
-- supplier sells at); it becomes the receiver's cost price.
create or replace function public.create_supply_order(
  p_shop_id uuid,
  p_items jsonb,
  p_reference text default null,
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
  v_order_id uuid;
  v_total numeric(12,2) := 0;
  v_item jsonb;
  v_product public.products;
  v_qty numeric(12,3);
  v_price numeric(12,2);
  v_count integer := 0;
begin
  select m.role into v_role
  from public.members m
  where m.shop_id = p_shop_id and m.user_id = v_uid;
  if v_role is null then
    raise exception 'not a member of this shop';
  end if;

  if p_items is null or jsonb_typeof(p_items) <> 'array'
     or jsonb_array_length(p_items) = 0 then
    raise exception 'p_items must be a non-empty JSON array';
  end if;

  insert into public.supply_orders (from_shop_id, reference, note, created_by)
  values (p_shop_id, p_reference, p_note, v_uid)
  returning id into v_order_id;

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

    insert into public.supply_order_items
      (supply_order_id, product_id, product_name, barcode, quantity, unit_price)
    values
      (v_order_id, v_product.id, v_product.name, v_product.barcode, v_qty, v_price);

    v_total := v_total + round(v_qty * v_price, 2);
  end loop;

  update public.supply_orders set total_amount = v_total where id = v_order_id;

  return jsonb_build_object(
    'supply_order_id', v_order_id,
    'status', 'draft',
    'total_amount', v_total,
    'items', v_count,
    'qr_token', (select qr_token from public.supply_orders where id = v_order_id)
  );
end;
$$;

-- ----------------------------------------------------------------
-- 3. issue_supply_order — deduct supplier stock, issue the invoice
-- ----------------------------------------------------------------
create or replace function public.issue_supply_order(p_order_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid uuid := (select auth.uid());
  v_order public.supply_orders;
  v_item record;
  v_balance numeric;
  v_doc jsonb;
begin
  select * into v_order from public.supply_orders where id = p_order_id;
  if not found then
    raise exception 'supply order not found';
  end if;
  if v_uid is not null and not exists (
    select 1 from public.members m
    where m.shop_id = v_order.from_shop_id and m.user_id = v_uid
  ) then
    raise exception 'only the supplying shop can issue this order';
  end if;
  if v_order.status <> 'draft' then
    raise exception 'only draft orders can be issued (status: %)', v_order.status;
  end if;

  -- The goods leave with the delivery: check and deduct stock now.
  for v_item in
    select * from public.supply_order_items where supply_order_id = p_order_id
  loop
    v_balance := public.stock_balance(v_item.product_id);
    if v_balance < v_item.quantity then
      raise exception 'insufficient stock for % (on hand: %, invoiced: %)',
        v_item.product_name, v_balance, v_item.quantity;
    end if;
    insert into public.stock_movements
      (shop_id, product_id, movement_type, quantity, unit_cost, note, supply_order_id, created_by)
    values (
      v_order.from_shop_id, v_item.product_id, 'sale', -v_item.quantity,
      (select cost_price from public.products where id = v_item.product_id),
      'Supply order delivery', p_order_id, v_uid
    );
  end loop;

  update public.supply_orders
  set status = 'issued', issued_at = now()
  where id = p_order_id;

  v_doc := public.issue_receipt(v_order.from_shop_id, 'supply_invoice', p_order_id);

  return jsonb_build_object(
    'supply_order_id', p_order_id,
    'status', 'issued',
    'qr_token', v_order.qr_token,
    'receipt_id', v_doc ->> 'receipt_id',
    'document_number', v_doc ->> 'receipt_number'
  );
end;
$$;

-- ----------------------------------------------------------------
-- 4. resolve_supply_order — the QR scan binds the receiving shop
-- ----------------------------------------------------------------
create or replace function public.resolve_supply_order(
  p_qr_token uuid,
  p_shop_id uuid
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid uuid := (select auth.uid());
  v_order public.supply_orders;
begin
  if v_uid is not null and not exists (
    select 1 from public.members m
    where m.shop_id = p_shop_id and m.user_id = v_uid
  ) then
    raise exception 'not a member of this shop';
  end if;

  select * into v_order
  from public.supply_orders
  where qr_token = p_qr_token;
  if not found then
    raise exception 'no supply order matches this QR code';
  end if;

  if v_order.to_shop_id is null then
    if v_order.status <> 'issued' then
      raise exception 'order has not been issued yet (status: %)', v_order.status;
    end if;
    if v_order.from_shop_id = p_shop_id then
      raise exception 'this is your own supply order';
    end if;
    update public.supply_orders
    set to_shop_id = p_shop_id, status = 'claimed', claimed_at = now()
    where id = v_order.id
    returning * into v_order;
  elsif v_order.to_shop_id <> p_shop_id then
    raise exception 'this supply order has already been claimed by another shop';
  end if;

  return jsonb_build_object(
    'supply_order', (
      select jsonb_build_object(
        'id', so.id,
        'status', so.status,
        'reference', so.reference,
        'note', so.note,
        'total_amount', so.total_amount,
        'accepted_amount', so.accepted_amount,
        'issued_at', so.issued_at
      )
      from public.supply_orders so where so.id = v_order.id
    ),
    'supplier', (
      select jsonb_build_object('name', s.name, 'phone', s.phone)
      from public.shops s where s.id = v_order.from_shop_id
    ),
    'items', (
      select coalesce(jsonb_agg(
        jsonb_build_object(
          'item_id', i.id,
          'product_name', i.product_name,
          'barcode', i.barcode,
          'quantity', i.quantity,
          'unit_price', i.unit_price,
          'line_total', i.line_total
        )
        order by i.id
      ), '[]'::jsonb)
      from public.supply_order_items i
      where i.supply_order_id = v_order.id
    )
  );
end;
$$;

-- ----------------------------------------------------------------
-- 5. accept_supply_order — per-line intake + supplier-side sale
-- ----------------------------------------------------------------
-- p_accepted: [{"item_id": "...", "quantity": 9}, ...] — lines that are
-- omitted default to their full invoiced quantity.
create or replace function public.accept_supply_order(
  p_order_id uuid,
  p_accepted jsonb default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid uuid := (select auth.uid());
  v_order public.supply_orders;
  v_item record;
  v_acc_qty numeric(12,3);
  v_requested numeric;
  v_accepted_total numeric(12,2) := 0;
  v_return_qty numeric(12,3);
  v_received uuid;
  v_sale_id uuid;
  v_sale_receipt bigint;
  v_lines integer := 0;
  v_doc jsonb;
begin
  select * into v_order from public.supply_orders where id = p_order_id;
  if not found then
    raise exception 'supply order not found';
  end if;
  if v_uid is not null and not exists (
    select 1 from public.members m
    where m.shop_id = v_order.to_shop_id and m.user_id = v_uid
  ) then
    raise exception 'only the receiving shop can accept this order';
  end if;
  if v_order.status <> 'claimed' then
    raise exception 'order must be claimed by scanning before acceptance (status: %)',
      v_order.status;
  end if;

  for v_item in
    select * from public.supply_order_items where supply_order_id = p_order_id
  loop
    v_received := null;
    v_requested := (
      select (elem ->> 'quantity')::numeric
      from jsonb_array_elements(coalesce(p_accepted, '[]'::jsonb)) elem
      where (elem ->> 'item_id')::uuid = v_item.id
    );
    v_acc_qty := coalesce(v_requested, v_item.quantity);

    if v_acc_qty < 0 or v_acc_qty > v_item.quantity then
      raise exception 'accepted quantity for % must be between 0 and %',
        v_item.product_name, v_item.quantity;
    end if;

    if v_acc_qty > 0 then
      -- Match the receiver's catalogue by barcode; create it if new.
      if v_item.received_product_id is not null then
        v_received := v_item.received_product_id;
      else
        select id into v_received
        from public.products
        where shop_id = v_order.to_shop_id
          and v_item.barcode is not null
          and barcode = v_item.barcode
          and is_active
        limit 1;
        if v_received is null then
          insert into public.products
            (shop_id, barcode, name, unit, cost_price, selling_price)
          values
            (v_order.to_shop_id, v_item.barcode, v_item.product_name, 'piece',
             v_item.unit_price, v_item.unit_price)
          returning id into v_received;
        end if;
      end if;

      -- The receiver's real cost: the invoice price.
      insert into public.stock_movements
        (shop_id, product_id, movement_type, quantity, unit_cost, note, supply_order_id, created_by)
      values (
        v_order.to_shop_id, v_received, 'intake', v_acc_qty, v_item.unit_price,
        'Supply intake', p_order_id, v_uid
      );
    end if;

    -- Anything not taken goes back on the supplier's shelf.
    v_return_qty := v_item.quantity - v_acc_qty;
    if v_return_qty > 0 then
      insert into public.stock_movements
        (shop_id, product_id, movement_type, quantity, unit_cost, note, supply_order_id, created_by)
      values (
        v_order.from_shop_id, v_item.product_id, 'adjustment', v_return_qty,
        (select cost_price from public.products where id = v_item.product_id),
        'Returned: not accepted on delivery', p_order_id, v_uid
      );
    end if;

    update public.supply_order_items
    set accepted_quantity = v_acc_qty, received_product_id = v_received
    where id = v_item.id;

    v_accepted_total := v_accepted_total + round(v_acc_qty * v_item.unit_price, 2);
    v_lines := v_lines + 1;
  end loop;

  if v_accepted_total = 0 then
    raise exception 'nothing was accepted — use reject_supply_order instead';
  end if;

  -- Recognise the supplier-side sale for exactly what was accepted.
  perform pg_advisory_xact_lock(hashtextextended('sale:' || v_order.from_shop_id::text, 0));
  select coalesce(max(s.receipt_number), 0) + 1
    into v_sale_receipt
  from public.sales s
  where s.shop_id = v_order.from_shop_id;

  insert into public.sales
    (shop_id, receipt_number, sold_by, sold_at, total_amount, client_uuid)
  values
    (v_order.from_shop_id, v_sale_receipt, v_order.created_by, now(),
     v_accepted_total, v_order.id)
  returning id into v_sale_id;

  insert into public.sale_items
    (sale_id, shop_id, product_id, quantity, unit_price, unit_cost)
  select
    v_sale_id,
    v_order.from_shop_id,
    i.product_id,
    i.accepted_quantity,
    i.unit_price,
    coalesce((select p.cost_price from public.products p where p.id = i.product_id), 0)
  from public.supply_order_items i
  where i.supply_order_id = p_order_id
    and i.accepted_quantity > 0;

  update public.supply_orders
  set status = 'accepted',
      resolved_at = now(),
      accepted_amount = v_accepted_total,
      sale_id = v_sale_id
  where id = p_order_id;

  v_doc := public.issue_receipt(v_order.to_shop_id, 'supply_grn', p_order_id);

  return jsonb_build_object(
    'supply_order_id', p_order_id,
    'status', 'accepted',
    'lines', v_lines,
    'accepted_amount', v_accepted_total,
    'sale_id', v_sale_id,
    'receipt_id', v_doc ->> 'receipt_id',
    'document_number', v_doc ->> 'receipt_number'
  );
end;
$$;

-- ----------------------------------------------------------------
-- 6. reject_supply_order — everything goes back to the supplier
-- ----------------------------------------------------------------
create or replace function public.reject_supply_order(
  p_order_id uuid,
  p_reason text default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid uuid := (select auth.uid());
  v_order public.supply_orders;
  v_item record;
begin
  select * into v_order from public.supply_orders where id = p_order_id;
  if not found then
    raise exception 'supply order not found';
  end if;
  if v_uid is not null and not exists (
    select 1 from public.members m
    where m.shop_id = v_order.to_shop_id and m.user_id = v_uid
  ) then
    raise exception 'only the receiving shop can reject this order';
  end if;
  if v_order.status <> 'claimed' then
    raise exception 'order must be claimed by scanning before rejection (status: %)',
      v_order.status;
  end if;

  for v_item in
    select * from public.supply_order_items where supply_order_id = p_order_id
  loop
    insert into public.stock_movements
      (shop_id, product_id, movement_type, quantity, unit_cost, note, supply_order_id, created_by)
    values (
      v_order.from_shop_id, v_item.product_id, 'adjustment', v_item.quantity,
      (select cost_price from public.products where id = v_item.product_id),
      coalesce('Returned: delivery rejected — ' || p_reason, 'Returned: delivery rejected'),
      p_order_id, v_uid
    );
    update public.supply_order_items
    set accepted_quantity = 0
    where id = v_item.id;
  end loop;

  update public.supply_orders
  set status = 'rejected', resolved_at = now(), accepted_amount = 0
  where id = p_order_id;

  return jsonb_build_object(
    'supply_order_id', p_order_id,
    'status', 'rejected'
  );
end;
$$;

-- ----------------------------------------------------------------
-- 7. pay_supply_order — manual payment for now (STK push later)
-- ----------------------------------------------------------------
-- Payments are recorded on the supplier's books (it is their sale),
-- but the payer must also see them: payer_shop_id keeps the receiving
-- shop in the loop for balance/statement queries.
alter table public.payments
  add column payer_shop_id uuid references public.shops (id) on delete set null;

create or replace function public.guard_payments_update()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if new.id is distinct from old.id
     or new.sale_id is distinct from old.sale_id
     or new.shop_id is distinct from old.shop_id
     or new.payer_shop_id is distinct from old.payer_shop_id
     or new.method is distinct from old.method
     or new.amount is distinct from old.amount
     or new.paid_at is distinct from old.paid_at then
    raise exception 'only the reference can be updated on a payment';
  end if;
  return new;
end;
$$;

drop policy if exists "payments_select_members" on public.payments;
create policy "payments_select_members"
  on public.payments for select
  to authenticated
  using (public.is_member_of(shop_id) or public.is_member_of(payer_shop_id));

create or replace function public.pay_supply_order(
  p_order_id uuid,
  p_amount numeric,
  p_method text,
  p_reference text default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid uuid := (select auth.uid());
  v_role public.shop_role;
  v_order public.supply_orders;
  v_paid numeric(12,2);
  v_remaining numeric(12,2);
begin
  select * into v_order from public.supply_orders where id = p_order_id;
  if not found then
    raise exception 'supply order not found';
  end if;

  select m.role into v_role
  from public.members m
  where m.shop_id = v_order.to_shop_id and m.user_id = v_uid;
  if v_uid is not null and v_role is distinct from 'owner' then
    raise exception 'only shop owners can pay suppliers';
  end if;

  if v_order.status not in ('accepted', 'completed') then
    raise exception 'orders can only be paid after acceptance (status: %)',
      v_order.status;
  end if;
  if p_method not in ('cash', 'mpesa', 'other') then
    raise exception 'payment_method must be cash, mpesa or other';
  end if;
  if p_amount is null or p_amount <= 0 then
    raise exception 'payment amount must be positive';
  end if;

  select coalesce(sum(pay.amount), 0) into v_paid
  from public.payments pay
  where pay.sale_id = v_order.sale_id;

  v_remaining := coalesce(v_order.accepted_amount, 0) - v_paid;
  if v_remaining <= 0 or p_amount > v_remaining then
    raise exception 'payment exceeds the outstanding balance (%)', v_remaining;
  end if;

  -- The money lands on the supplier's books (it is their sale);
  -- payer_shop_id keeps the payer's view working under RLS.
  insert into public.payments (sale_id, shop_id, payer_shop_id, method, amount, reference)
  values (v_order.sale_id, v_order.from_shop_id, v_order.to_shop_id,
          p_method::public.payment_method, p_amount, p_reference);

  v_paid := v_paid + p_amount;
  v_remaining := coalesce(v_order.accepted_amount, 0) - v_paid;

  if v_remaining <= 0 then
    update public.supply_orders set status = 'completed' where id = p_order_id;
  end if;

  return jsonb_build_object(
    'supply_order_id', p_order_id,
    'status', case when v_remaining <= 0 then 'completed' else 'accepted' end,
    'paid_amount', v_paid,
    'balance', greatest(v_remaining, 0)
  );
end;
$$;

-- ----------------------------------------------------------------
-- 8. delete_supply_order — drafts only
-- ----------------------------------------------------------------
create or replace function public.delete_supply_order(p_order_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid uuid := (select auth.uid());
  v_role public.shop_role;
  v_order public.supply_orders;
begin
  select * into v_order from public.supply_orders where id = p_order_id;
  if not found then
    raise exception 'supply order not found';
  end if;

  select m.role into v_role
  from public.members m
  where m.shop_id = v_order.from_shop_id and m.user_id = v_uid;
  if v_uid is not null and v_role is distinct from 'owner' then
    raise exception 'only shop owners can delete supply orders';
  end if;
  if v_order.status <> 'draft' then
    raise exception 'only draft orders can be deleted (status: %)', v_order.status;
  end if;

  delete from public.supply_orders where id = p_order_id;
  return jsonb_build_object('deleted', true, 'supply_order_id', p_order_id);
end;
$$;

-- ----------------------------------------------------------------
-- 9. Balance view
-- ----------------------------------------------------------------
-- The supplier-side sale is only visible to the supplier's shop under
-- RLS, so the paid amount is computed by a SECURITY DEFINER helper that
-- enforces its own party check instead of joining sales as the caller.
create or replace function public.supply_order_paid(p_order_id uuid)
returns numeric
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce(sum(pay.amount), 0)
  from public.supply_orders so
  join public.payments pay on pay.sale_id = so.sale_id
  where so.id = p_order_id
    and (public.is_member_of(so.from_shop_id) or public.is_member_of(so.to_shop_id));
$$;

revoke execute on function public.supply_order_paid(uuid) from public, anon;
grant execute on function public.supply_order_paid(uuid) to authenticated, service_role;

create or replace view public.supply_order_balances
with (security_invoker = true) as
select
  so.id as supply_order_id,
  so.from_shop_id,
  so.to_shop_id,
  so.status,
  so.total_amount,
  so.accepted_amount,
  public.supply_order_paid(so.id)::numeric(12,2) as paid_amount,
  greatest(coalesce(so.accepted_amount, 0) - public.supply_order_paid(so.id), 0)
    ::numeric(12,2) as balance
from public.supply_orders so;

-- ----------------------------------------------------------------
-- 10. Grants and RLS
-- ----------------------------------------------------------------
revoke execute on function public.create_supply_order(uuid, jsonb, text, text) from public, anon;
revoke execute on function public.issue_supply_order(uuid) from public, anon;
revoke execute on function public.resolve_supply_order(uuid, uuid) from public, anon;
revoke execute on function public.accept_supply_order(uuid, jsonb) from public, anon;
revoke execute on function public.reject_supply_order(uuid, text) from public, anon;
revoke execute on function public.pay_supply_order(uuid, numeric, text, text) from public, anon;
revoke execute on function public.delete_supply_order(uuid) from public, anon;

grant execute on function public.create_supply_order(uuid, jsonb, text, text) to authenticated, service_role;
grant execute on function public.issue_supply_order(uuid) to authenticated, service_role;
grant execute on function public.resolve_supply_order(uuid, uuid) to authenticated, service_role;
grant execute on function public.accept_supply_order(uuid, jsonb) to authenticated, service_role;
grant execute on function public.reject_supply_order(uuid, text) to authenticated, service_role;
grant execute on function public.pay_supply_order(uuid, numeric, text, text) to authenticated, service_role;
grant execute on function public.delete_supply_order(uuid) to authenticated, service_role;

alter table public.supply_orders enable row level security;
alter table public.supply_order_items enable row level security;

-- Both sides of the trade see the order; writes only via functions.
drop policy if exists "supply_orders_select_parties" on public.supply_orders;
create policy "supply_orders_select_parties"
  on public.supply_orders for select
  to authenticated
  using (public.is_member_of(from_shop_id) or public.is_member_of(to_shop_id));

drop policy if exists "supply_order_items_select_parties" on public.supply_order_items;
create policy "supply_order_items_select_parties"
  on public.supply_order_items for select
  to authenticated
  using (public.can_see_supply_order(supply_order_id));
