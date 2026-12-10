-- Kabo — credit functions (duka book)
-- ---------------------------------------------------------------
-- create_sale gains a 'credit' payment method and customer links;
-- record_repayment closes the balance; customer_statement answers
-- "how much does this customer owe?".

-- ----------------------------------------------------------------
-- 1. Sales: customer link + credit sales
-- ----------------------------------------------------------------
-- customer_id is protected like the other sale fields.
create or replace function public.guard_sales_update()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if new.id is distinct from old.id
     or new.shop_id is distinct from old.shop_id
     or new.receipt_number is distinct from old.receipt_number
     or new.sold_at is distinct from old.sold_at
     or new.total_amount is distinct from old.total_amount
     or new.status is distinct from old.status
     or new.client_uuid is distinct from old.client_uuid
     or new.customer_id is distinct from old.customer_id then
    raise exception 'only mpesa_reference can be updated on a sale';
  end if;
  return new;
end;
$$;

drop function if exists public.create_sale(uuid, jsonb, text, text, uuid, timestamptz);

-- payment_method: cash | mpesa | other | credit.
-- 'credit' writes NO payment row — the balance is repaid through
-- record_repayment() and derived, never stored.
create or replace function public.create_sale(
  p_shop_id uuid,
  p_items jsonb,
  p_payment_method text,
  p_mpesa_reference text default null,
  p_client_uuid uuid default null,
  p_sold_at timestamptz default now(),
  p_customer_id uuid default null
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
  v_doc jsonb;
begin
  select m.role into v_role
  from public.members m
  where m.shop_id = p_shop_id and m.user_id = v_uid;
  if v_role is null then
    raise exception 'not a member of this shop';
  end if;

  if p_payment_method not in ('cash', 'mpesa', 'other', 'credit') then
    raise exception 'payment_method must be cash, mpesa, other or credit';
  end if;
  if p_payment_method = 'credit' and p_customer_id is null then
    raise exception 'credit sales need a customer';
  end if;
  if p_items is null or jsonb_typeof(p_items) <> 'array'
     or jsonb_array_length(p_items) = 0 then
    raise exception 'p_items must be a non-empty JSON array';
  end if;
  if p_customer_id is not null and not exists (
    select 1 from public.customers c
    where c.id = p_customer_id and c.shop_id = p_shop_id
  ) then
    raise exception 'customer not found in this shop';
  end if;

  -- Idempotency for offline sync.
  if p_client_uuid is not null then
    select s.id into v_existing
    from public.sales s
    where s.client_uuid = p_client_uuid and s.shop_id = p_shop_id;
    if v_existing is not null then
      return jsonb_build_object('sale_id', v_existing, 'replayed', true);
    end if;
  end if;

  perform 1
  from public.products p
  where p.id in (
    select (elem ->> 'product_id')::uuid from jsonb_array_elements(p_items) elem
  )
  for update;

  perform pg_advisory_xact_lock(hashtextextended('sale:' || p_shop_id::text, 0));
  select coalesce(max(s.receipt_number), 0) + 1
    into v_receipt
  from public.sales s
  where s.shop_id = p_shop_id;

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

  insert into public.sales
    (shop_id, receipt_number, sold_by, sold_at, total_amount, mpesa_reference, client_uuid, customer_id)
  values
    (p_shop_id, v_receipt, v_uid, p_sold_at, v_total, p_mpesa_reference, p_client_uuid, p_customer_id)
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

  -- Credit sales carry no payment row; the balance is repaid later.
  if p_payment_method <> 'credit' then
    insert into public.payments (sale_id, shop_id, method, amount, reference)
    values (v_sale_id, p_shop_id, p_payment_method::public.payment_method, v_total, p_mpesa_reference);
  end if;

  v_doc := public.issue_receipt(p_shop_id, 'sale', v_sale_id);

  return jsonb_build_object(
    'sale_id', v_sale_id,
    'receipt_number', v_receipt,
    'total_amount', v_total,
    'items', v_count,
    'replayed', false,
    'payment_status', case when p_payment_method = 'credit' then 'credit' else 'paid' end,
    'receipt_id', v_doc ->> 'receipt_id',
    'document_number', v_doc ->> 'receipt_number'
  );
end;
$$;

revoke execute on function public.create_sale(uuid, jsonb, text, text, uuid, timestamptz, uuid) from public, anon;
grant execute on function public.create_sale(uuid, jsonb, text, text, uuid, timestamptz, uuid) to authenticated, service_role;

-- ----------------------------------------------------------------
-- 2. record_repayment — money back from a customer
-- ----------------------------------------------------------------
create or replace function public.record_repayment(
  p_shop_id uuid,
  p_customer_id uuid,
  p_amount numeric,
  p_method text,
  p_sale_id uuid default null,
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
  v_repayment_id uuid;
  v_sale_balance numeric(12,2);
  v_doc jsonb;
begin
  select m.role into v_role
  from public.members m
  where m.shop_id = p_shop_id and m.user_id = v_uid;
  if v_role is null then
    raise exception 'not a member of this shop';
  end if;

  if p_amount is null or p_amount <= 0 then
    raise exception 'repayment amount must be positive';
  end if;
  if p_method not in ('cash', 'mpesa', 'other') then
    raise exception 'method must be cash, mpesa or other';
  end if;
  if not exists (
    select 1 from public.customers c
    where c.id = p_customer_id and c.shop_id = p_shop_id
  ) then
    raise exception 'customer not found in this shop';
  end if;

  -- Allocated to a specific sale: never more than that sale's balance.
  if p_sale_id is not null then
    select greatest(s.total_amount - coalesce(sum(r.amount), 0), 0)
      into v_sale_balance
    from public.sales s
    left join public.credit_repayments r on r.sale_id = s.id
    where s.id = p_sale_id
      and s.shop_id = p_shop_id
      and s.customer_id = p_customer_id
    group by s.id, s.total_amount;
    if v_sale_balance is null then
      raise exception 'credit sale not found for this customer';
    end if;
    if p_amount > v_sale_balance then
      raise exception 'repayment exceeds the sale balance (%)', v_sale_balance;
    end if;
  else
    -- Unallocated: cap at the customer's overall outstanding balance.
    v_sale_balance := public.customer_balance(p_customer_id);
    if v_sale_balance <= 0 then
      raise exception 'customer has no outstanding balance';
    end if;
    if p_amount > v_sale_balance then
      raise exception 'repayment exceeds the outstanding balance (%)', v_sale_balance;
    end if;
  end if;

  insert into public.credit_repayments
    (shop_id, customer_id, sale_id, amount, method, reference, recorded_by)
  values
    (p_shop_id, p_customer_id, p_sale_id, p_amount,
     p_method::public.payment_method, p_reference, v_uid)
  returning id into v_repayment_id;

  v_doc := public.issue_receipt(p_shop_id, 'repayment', v_repayment_id);

  return jsonb_build_object(
    'repayment_id', v_repayment_id,
    'customer_id', p_customer_id,
    'amount', p_amount,
    'outstanding_balance', public.customer_balance(p_customer_id),
    'receipt_id', v_doc ->> 'receipt_id',
    'document_number', v_doc ->> 'receipt_number'
  );
end;
$$;

-- ----------------------------------------------------------------
-- 3. Balances and statements
-- ----------------------------------------------------------------
create or replace function public.customer_balance(p_customer_id uuid)
returns numeric
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce((
    select sum(s.total_amount)
    from public.sales s
    where s.customer_id = p_customer_id and s.status = 'completed'
  ), 0) - coalesce((
    select sum(r.amount)
    from public.credit_repayments r
    where r.customer_id = p_customer_id
  ), 0);
$$;

create or replace function public.customer_statement(
  p_customer_id uuid,
  p_from date default null,
  p_to date default null
)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_uid uuid := (select auth.uid());
  v_customer public.customers;
begin
  select * into v_customer from public.customers where id = p_customer_id;
  if not found then
    raise exception 'customer not found';
  end if;
  if v_uid is not null and not exists (
    select 1 from public.members m
    where m.shop_id = v_customer.shop_id and m.user_id = v_uid
  ) then
    raise exception 'not a member of this shop';
  end if;

  return jsonb_build_object(
    'customer', jsonb_build_object(
      'id', v_customer.id, 'name', v_customer.name, 'phone', v_customer.phone
    ),
    'credit_total', coalesce((
      select sum(s.total_amount) from public.sales s
      where s.customer_id = p_customer_id
        and (p_from is null or s.sold_at >= p_from::timestamptz)
        and (p_to is null or s.sold_at < (p_to + 1)::timestamptz)
    ), 0),
    'repaid_total', coalesce((
      select sum(r.amount) from public.credit_repayments r
      where r.customer_id = p_customer_id
        and (p_from is null or r.created_at >= p_from::timestamptz)
        and (p_to is null or r.created_at < (p_to + 1)::timestamptz)
    ), 0),
    'balance', public.customer_balance(p_customer_id),
    'sales', (
      select coalesce(jsonb_agg(
        jsonb_build_object(
          'sale_id', s.id,
          'receipt_number', s.receipt_number,
          'sold_at', s.sold_at,
          'total', s.total_amount,
          'repaid', coalesce((
            select sum(r.amount) from public.credit_repayments r where r.sale_id = s.id
          ), 0)
        )
        order by s.sold_at
      ), '[]'::jsonb)
      from public.sales s
      where s.customer_id = p_customer_id
        and (p_from is null or s.sold_at >= p_from::timestamptz)
        and (p_to is null or s.sold_at < (p_to + 1)::timestamptz)
    ),
    'repayments', (
      select coalesce(jsonb_agg(
        jsonb_build_object(
          'repayment_id', r.id,
          'amount', r.amount,
          'method', r.method,
          'reference', r.reference,
          'created_at', r.created_at
        )
        order by r.created_at
      ), '[]'::jsonb)
      from public.credit_repayments r
      where r.customer_id = p_customer_id
        and (p_from is null or r.created_at >= p_from::timestamptz)
        and (p_to is null or r.created_at < (p_to + 1)::timestamptz)
    )
  );
end;
$$;

create or replace view public.customer_balances
with (security_invoker = true) as
select
  c.id as customer_id,
  c.shop_id,
  c.name,
  c.phone,
  public.customer_balance(c.id)::numeric(12,2) as balance
from public.customers c;

-- ----------------------------------------------------------------
-- 4. issue_receipt: repayment slips (+ customer on sale receipts)
-- ----------------------------------------------------------------
create or replace function public.issue_receipt(
  p_shop_id uuid,
  p_receipt_type text,
  p_source_id uuid,
  p_template_id uuid default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid uuid := (select auth.uid());
  v_role public.shop_role;
  v_sale public.sales;
  v_order public.supply_orders;
  v_repayment public.credit_repayments;
  v_snapshot jsonb;
  v_template uuid;
  v_number bigint;
  v_receipt_id uuid;
begin
  select m.role into v_role
  from public.members m
  where m.shop_id = p_shop_id and m.user_id = v_uid;
  if v_uid is not null and v_role is null then
    raise exception 'not a member of this shop';
  end if;

  if p_receipt_type = 'sale' then
    select * into v_sale
    from public.sales s
    where s.id = p_source_id and s.shop_id = p_shop_id;
    if not found then
      raise exception 'sale not found in this shop';
    end if;

    v_snapshot := jsonb_build_object(
      'receipt_type', 'sale',
      'generated_at', now(),
      'shop', (
        select jsonb_build_object('name', s.name, 'phone', s.phone, 'kra_pin', s.kra_pin)
        from public.shops s where s.id = p_shop_id
      ),
      'sale', jsonb_build_object(
        'sale_id', v_sale.id,
        'receipt_number', v_sale.receipt_number,
        'sold_at', v_sale.sold_at,
        'status', v_sale.status,
        'mpesa_reference', v_sale.mpesa_reference
      ),
      'cashier', (
        select jsonb_build_object('full_name', p.full_name)
        from public.profiles p where p.id = v_sale.sold_by
      ),
      'customer', (
        select jsonb_build_object('name', c.name, 'phone', c.phone)
        from public.customers c where c.id = v_sale.customer_id
      ),
      'items', (
        select coalesce(jsonb_agg(
          jsonb_build_object(
            'name', pr.name,
            'quantity', si.quantity,
            'unit_price', si.unit_price,
            'line_total', si.line_total
          )
          order by si.id
        ), '[]'::jsonb)
        from public.sale_items si
        join public.products pr on pr.id = si.product_id
        where si.sale_id = v_sale.id
      ),
      'payments', (
        select coalesce(jsonb_agg(
          jsonb_build_object('method', pay.method, 'amount', pay.amount, 'reference', pay.reference)
          order by pay.paid_at
        ), '[]'::jsonb)
        from public.payments pay
        where pay.sale_id = v_sale.id
      ),
      'totals', jsonb_build_object('total', v_sale.total_amount)
    );
  elsif p_receipt_type in ('supply_invoice', 'supply_grn') then
    select * into v_order
    from public.supply_orders so
    where so.id = p_source_id;
    if not found then
      raise exception 'supply order not found';
    end if;
    if p_receipt_type = 'supply_invoice' and v_order.from_shop_id <> p_shop_id then
      raise exception 'supply invoices are issued by the supplying shop';
    end if;
    if p_receipt_type = 'supply_grn' and v_order.to_shop_id is distinct from p_shop_id then
      raise exception 'goods-received notes are issued by the receiving shop';
    end if;

    v_snapshot := jsonb_build_object(
      'receipt_type', p_receipt_type,
      'generated_at', now(),
      'shop', (
        select jsonb_build_object('name', s.name, 'phone', s.phone, 'kra_pin', s.kra_pin)
        from public.shops s where s.id = p_shop_id
      ),
      'counterparty', (
        select jsonb_build_object('name', s.name, 'phone', s.phone)
        from public.shops s
        where s.id = case
          when p_receipt_type = 'supply_invoice' then v_order.to_shop_id
          else v_order.from_shop_id
        end
      ),
      'order', jsonb_build_object(
        'supply_order_id', v_order.id,
        'reference', v_order.reference,
        'note', v_order.note,
        'status', v_order.status,
        'issued_at', v_order.issued_at,
        'resolved_at', v_order.resolved_at
      ),
      'items', (
        select coalesce(jsonb_agg(
          jsonb_build_object(
            'name', i.product_name,
            'quantity', case when p_receipt_type = 'supply_grn'
                             then i.accepted_quantity else i.quantity end,
            'invoiced_quantity', i.quantity,
            'accepted_quantity', i.accepted_quantity,
            'unit_price', i.unit_price,
            'line_total', case when p_receipt_type = 'supply_grn'
                               then round(i.accepted_quantity * i.unit_price, 2)
                               else i.line_total end
          )
          order by i.id
        ), '[]'::jsonb)
        from public.supply_order_items i
        where i.supply_order_id = v_order.id
      ),
      'totals', jsonb_build_object(
        'total', case when p_receipt_type = 'supply_grn'
                      then coalesce(v_order.accepted_amount, 0)
                      else v_order.total_amount end
      )
    );
  elsif p_receipt_type = 'repayment' then
    select * into v_repayment
    from public.credit_repayments r
    where r.id = p_source_id and r.shop_id = p_shop_id;
    if not found then
      raise exception 'repayment not found in this shop';
    end if;

    v_snapshot := jsonb_build_object(
      'receipt_type', 'repayment',
      'generated_at', now(),
      'shop', (
        select jsonb_build_object('name', s.name, 'phone', s.phone, 'kra_pin', s.kra_pin)
        from public.shops s where s.id = p_shop_id
      ),
      'customer', (
        select jsonb_build_object('name', c.name, 'phone', c.phone)
        from public.customers c where c.id = v_repayment.customer_id
      ),
      'repayment', jsonb_build_object(
        'repayment_id', v_repayment.id,
        'amount', v_repayment.amount,
        'method', v_repayment.method,
        'reference', v_repayment.reference,
        'created_at', v_repayment.created_at
      ),
      'totals', jsonb_build_object('total', v_repayment.amount)
    );
  else
    raise exception 'receipt type % is not supported yet', p_receipt_type;
  end if;

  -- Template: the shop's default unless one is named.
  if p_template_id is not null then
    select id into v_template
    from public.receipt_templates
    where id = p_template_id and shop_id = p_shop_id;
    if not found then
      raise exception 'template not found in this shop';
    end if;
  else
    select id into v_template
    from public.receipt_templates
    where shop_id = p_shop_id and is_default
    limit 1;
  end if;

  perform pg_advisory_xact_lock(
    hashtextextended('receipt:' || p_shop_id::text || ':' || p_receipt_type, 0)
  );
  select coalesce(max(r.receipt_number), 0) + 1
    into v_number
  from public.receipts r
  where r.shop_id = p_shop_id
    and r.receipt_type = p_receipt_type::public.receipt_type;

  insert into public.receipts
    (shop_id, receipt_type, receipt_number, template_id, sale_id, supply_order_id, customer_id, snapshot, created_by)
  values (
    p_shop_id,
    p_receipt_type::public.receipt_type,
    v_number,
    v_template,
    case when p_receipt_type = 'sale' then v_sale.id end,
    case when p_receipt_type in ('supply_invoice', 'supply_grn') then v_order.id end,
    case when p_receipt_type = 'repayment' then v_repayment.customer_id
         else v_sale.customer_id end,
    v_snapshot,
    coalesce(v_uid, v_sale.sold_by, v_order.created_by, v_repayment.recorded_by)
  )
  returning id into v_receipt_id;

  return jsonb_build_object(
    'receipt_id', v_receipt_id,
    'receipt_number', v_number,
    'receipt_type', p_receipt_type
  );
end;
$$;

revoke execute on function public.issue_receipt(uuid, text, uuid, uuid) from public, anon;
grant execute on function public.issue_receipt(uuid, text, uuid, uuid) to authenticated, service_role;

-- ----------------------------------------------------------------
-- 5. Grants and RLS
-- ----------------------------------------------------------------
revoke execute on function public.record_repayment(uuid, uuid, numeric, text, uuid, text) from public, anon;
revoke execute on function public.customer_balance(uuid) from public, anon;
revoke execute on function public.customer_statement(uuid, date, date) from public, anon;
grant execute on function public.record_repayment(uuid, uuid, numeric, text, uuid, text) to authenticated, service_role;
grant execute on function public.customer_balance(uuid) to authenticated, service_role;
grant execute on function public.customer_statement(uuid, date, date) to authenticated, service_role;

alter table public.customers enable row level security;
alter table public.credit_repayments enable row level security;

drop policy if exists "customers_select_members" on public.customers;
create policy "customers_select_members"
  on public.customers for select
  to authenticated
  using (public.is_member_of(shop_id));

drop policy if exists "customers_insert_members" on public.customers;
create policy "customers_insert_members"
  on public.customers for insert
  to authenticated
  with check (public.is_member_of(shop_id));

drop policy if exists "customers_update_members" on public.customers;
create policy "customers_update_members"
  on public.customers for update
  to authenticated
  using (public.is_member_of(shop_id))
  with check (public.is_member_of(shop_id));

drop policy if exists "customers_delete_owner" on public.customers;
create policy "customers_delete_owner"
  on public.customers for delete
  to authenticated
  using (public.is_owner_of(shop_id));

-- Repayments are written only via record_repayment() so the receipt
-- and the balance can never drift apart. The "rejected" policies make
-- edit attempts reach the append-only trigger instead of default-deny's
-- silent zero-row update.
drop policy if exists "credit_repayments_select_members" on public.credit_repayments;
create policy "credit_repayments_select_members"
  on public.credit_repayments for select
  to authenticated
  using (public.is_member_of(shop_id));

drop policy if exists "credit_repayments_update_rejected" on public.credit_repayments;
create policy "credit_repayments_update_rejected"
  on public.credit_repayments for update
  to authenticated
  using (true);

drop policy if exists "credit_repayments_delete_rejected" on public.credit_repayments;
create policy "credit_repayments_delete_rejected"
  on public.credit_repayments for delete
  to authenticated
  using (true);
