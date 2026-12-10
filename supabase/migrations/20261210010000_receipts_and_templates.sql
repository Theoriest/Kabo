-- Kabo — receipts and templates
-- ---------------------------------------------------------------
-- Every document Kabo produces (sale receipt, supply invoice,
-- goods-received note, repayment slip) is stored as a receipt:
--
--   * `receipts.snapshot` captures the *data* of the document at the
--     moment it was issued (prices as they were, cashier, totals), so
--     reprints are faithful forever even after prices change.
--   * `receipt_templates` holds per-shop presentation (header, footer,
--     logo, paper width 58/80mm, EN/SW labels).
--   * Rendering (HTML / ESC-POS / PDF) happens in the receipt-render
--     Edge Function; printing is done by the PWA.
--
-- Receipts are immutable: corrections produce new documents, never
-- edits — the same audit rule as the stock ledger.
--
-- supply_order_id / customer_id are plain uuid columns until their
-- tables land in the next steps; the FKs are added there.

-- ----------------------------------------------------------------
-- 1. Types and templates
-- ----------------------------------------------------------------
create type public.receipt_type as enum
  ('sale', 'supply_invoice', 'supply_grn', 'repayment');

create table public.receipt_templates (
  id             uuid primary key default gen_random_uuid(),
  shop_id        uuid not null references public.shops (id) on delete cascade,
  name           text not null check (char_length(name) between 1 and 60),
  -- Presentation settings: header/footer text, logo, column labels,
  -- which optional blocks to show (cashier, customer, cost...).
  config         jsonb not null default '{}'::jsonb,
  paper_width_mm integer not null default 80 check (paper_width_mm in (58, 80)),
  language       text not null default 'en' check (language in ('en', 'sw')),
  is_default     boolean not null default false,
  created_at     timestamptz not null default now(),
  updated_at     timestamptz not null default now()
);

comment on table public.receipt_templates is
  'Per-shop receipt layout (presentation only). The document data lives in receipts.snapshot.';

-- Exactly one default template per shop.
create unique index receipt_templates_default_uidx
  on public.receipt_templates (shop_id)
  where is_default;

-- ----------------------------------------------------------------
-- 2. Receipts (immutable documents)
-- ----------------------------------------------------------------
create table public.receipts (
  id               uuid primary key default gen_random_uuid(),
  shop_id          uuid not null references public.shops (id) on delete cascade,
  receipt_type     public.receipt_type not null,
  receipt_number   bigint not null,
  template_id      uuid references public.receipt_templates (id) on delete set null,
  sale_id          uuid references public.sales (id) on delete set null,
  supply_order_id  uuid,   -- FK added when supply_orders lands
  customer_id      uuid,   -- FK added when customers land
  snapshot         jsonb not null,
  created_by       uuid references auth.users (id) on delete set null,
  created_at       timestamptz not null default now(),
  unique (shop_id, receipt_type, receipt_number)
);

comment on table public.receipts is
  'Issued documents. snapshot is the rendered data at issue time; reprints never change it.';

create index receipts_shop_type_idx
  on public.receipts (shop_id, receipt_type, created_at desc);
create index receipts_sale_idx on public.receipts (sale_id);

create or replace function public.block_receipt_mutation()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  raise exception 'receipts are immutable; issue a new document instead';
end;
$$;

drop trigger if exists receipts_immutable on public.receipts;
create trigger receipts_immutable
  before update or delete on public.receipts
  for each row execute function public.block_receipt_mutation();

-- ----------------------------------------------------------------
-- 3. issue_receipt — build the snapshot and store the document
-- ----------------------------------------------------------------
-- p_source_id: sale_id for 'sale'; later the supply order / repayment id.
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
  else
    -- Extended by later migrations (supply_invoice, supply_grn, repayment).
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
    (shop_id, receipt_type, receipt_number, template_id, sale_id, snapshot, created_by)
  values (
    p_shop_id,
    p_receipt_type::public.receipt_type,
    v_number,
    v_template,
    case when p_receipt_type = 'sale' then v_sale.id end,
    v_snapshot,
    coalesce(v_uid, v_sale.sold_by)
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
-- 4. create_sale issues its receipt in the same transaction
-- ----------------------------------------------------------------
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
  v_doc jsonb;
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

  -- Issue the receipt document in the same transaction as the sale.
  v_doc := public.issue_receipt(p_shop_id, 'sale', v_sale_id);

  return jsonb_build_object(
    'sale_id', v_sale_id,
    'receipt_number', v_receipt,
    'total_amount', v_total,
    'items', v_count,
    'replayed', false,
    'receipt_id', v_doc ->> 'receipt_id',
    'document_number', v_doc ->> 'receipt_number'
  );
end;
$$;

revoke execute on function public.create_sale(uuid, jsonb, text, text, uuid, timestamptz) from public, anon;
grant execute on function public.create_sale(uuid, jsonb, text, text, uuid, timestamptz) to authenticated, service_role;

-- ----------------------------------------------------------------
-- 5. Row-level security
-- ----------------------------------------------------------------
alter table public.receipt_templates enable row level security;
alter table public.receipts enable row level security;

drop policy if exists "receipt_templates_select_members" on public.receipt_templates;
create policy "receipt_templates_select_members"
  on public.receipt_templates for select
  to authenticated
  using (public.is_member_of(shop_id));

-- Templates are shop presentation: owners manage them.
drop policy if exists "receipt_templates_insert_owner" on public.receipt_templates;
create policy "receipt_templates_insert_owner"
  on public.receipt_templates for insert
  to authenticated
  with check (public.is_owner_of(shop_id));

drop policy if exists "receipt_templates_update_owner" on public.receipt_templates;
create policy "receipt_templates_update_owner"
  on public.receipt_templates for update
  to authenticated
  using (public.is_owner_of(shop_id))
  with check (public.is_owner_of(shop_id));

drop policy if exists "receipt_templates_delete_owner" on public.receipt_templates;
create policy "receipt_templates_delete_owner"
  on public.receipt_templates for delete
  to authenticated
  using (public.is_owner_of(shop_id));

drop policy if exists "receipts_select_members" on public.receipts;
create policy "receipts_select_members"
  on public.receipts for select
  to authenticated
  using (public.is_member_of(shop_id));

-- Issued documents are immutable; the "rejected" policies make edit
-- attempts reach the immutability trigger for a clear error instead of
-- default-deny's silent zero-row update.
drop policy if exists "receipts_update_rejected" on public.receipts;
create policy "receipts_update_rejected"
  on public.receipts for update
  to authenticated
  using (true);

drop policy if exists "receipts_delete_rejected" on public.receipts;
create policy "receipts_delete_rejected"
  on public.receipts for delete
  to authenticated
  using (true);
