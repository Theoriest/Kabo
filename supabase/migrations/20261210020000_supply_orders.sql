-- Kabo — supply orders (shop-to-shop deliveries)
-- ---------------------------------------------------------------
-- The supplier scenario: one shop (a wholesaler — still just a Kabo
-- shop) creates an invoice of goods, shows a QR code; the receiving
-- shop scans it, confirms the delivery line by line, takes the stock
-- in, and pays the supplier.
--
-- Lifecycle:  draft -> issued -> claimed -> accepted -> completed
--                                      \-> rejected
--
-- Stock & money semantics (audit-friendly, ledger-consistent):
--   * ISSUE deducts the supplier's stock ('sale' movements linked to
--     the order) — the goods physically leave with the delivery.
--   * ACCEPT writes intake at the receiving shop at INVOICE prices
--     (their real cost), per line with accepted quantities, and
--     recognises the supplier-side SALE (revenue + P&L) for exactly
--     what was accepted.
--   * Shortfalls / rejection return goods to the supplier's stock as
--     compensating 'adjustment' movements (the ledger is append-only).
--   * PAY records money against the supplier-side sale (cash or a
--     typed M-Pesa reference for now; STK push later writes the same
--     records). Fully paid => order completed.

create type public.supply_order_status as enum
  ('draft', 'issued', 'claimed', 'accepted', 'rejected', 'completed');

-- ----------------------------------------------------------------
-- 1. Tables
-- ----------------------------------------------------------------
create table public.supply_orders (
  id              uuid primary key default gen_random_uuid(),
  from_shop_id    uuid not null references public.shops (id) on delete cascade,
  to_shop_id      uuid references public.shops (id) on delete set null,
  -- Unguessable capability shown as the QR code; the scan binds the
  -- receiving shop (resolve_supply_order).
  qr_token        uuid not null unique default gen_random_uuid(),
  status          public.supply_order_status not null default 'draft',
  reference       text,             -- supplier's delivery-note number
  note            text,
  total_amount    numeric(12,2) not null default 0 check (total_amount >= 0),
  accepted_amount numeric(12,2) check (accepted_amount >= 0),
  -- The supplier-side sale, recognised at acceptance.
  sale_id         uuid references public.sales (id) on delete set null,
  issued_at       timestamptz,
  claimed_at      timestamptz,
  resolved_at     timestamptz,
  created_by      uuid references auth.users (id) on delete set null,
  created_at      timestamptz not null default now(),
  updated_at      timestamptz not null default now(),
  constraint claimed_needs_shop check (
    status in ('draft', 'issued') or to_shop_id is not null
  )
);

comment on table public.supply_orders is
  'Delivery from one Kabo shop to another: QR invoice, per-line acceptance, payment.';

create index supply_orders_from_idx on public.supply_orders (from_shop_id, created_at desc);
create index supply_orders_to_idx on public.supply_orders (to_shop_id, created_at desc);

create table public.supply_order_items (
  id                 uuid primary key default gen_random_uuid(),
  supply_order_id    uuid not null references public.supply_orders (id) on delete cascade,
  product_id         uuid not null references public.products (id) on delete restrict,
  -- Snapshot of the supplier's catalogue at issue time.
  product_name       text not null,
  barcode            text,
  quantity           numeric(12,3) not null check (quantity > 0),
  unit_price         numeric(12,2) not null check (unit_price >= 0),
  line_total         numeric(12,2) generated always as (
                       round(quantity * unit_price, 2)
                     ) stored,
  accepted_quantity  numeric(12,3) not null default 0
                     check (accepted_quantity >= 0 and accepted_quantity <= quantity),
  -- Where the goods landed in the receiving shop's catalogue.
  received_product_id uuid references public.products (id) on delete set null
);

create index supply_order_items_order_idx on public.supply_order_items (supply_order_id);

-- Movement ledger rows can reference the supply order they came from
-- (supplier-side 'sale' movements at issue, returns on shortfall).
alter table public.stock_movements
  add column supply_order_id uuid references public.supply_orders (id) on delete set null;
create index stock_movements_supply_order_idx
  on public.stock_movements (supply_order_id);

-- Receipts of type supply_invoice / supply_grn link here.
alter table public.receipts
  add constraint receipts_supply_order_fk
  foreign key (supply_order_id) references public.supply_orders (id) on delete set null;

drop trigger if exists supply_orders_set_updated_at on public.supply_orders;
create trigger supply_orders_set_updated_at
  before update on public.supply_orders
  for each row execute function public.set_updated_at();

-- ----------------------------------------------------------------
-- 2. issue_receipt: supply documents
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
    (shop_id, receipt_type, receipt_number, template_id, sale_id, supply_order_id, snapshot, created_by)
  values (
    p_shop_id,
    p_receipt_type::public.receipt_type,
    v_number,
    v_template,
    case when p_receipt_type = 'sale' then v_sale.id end,
    case when p_receipt_type in ('supply_invoice', 'supply_grn') then v_order.id end,
    v_snapshot,
    coalesce(v_uid, v_sale.sold_by, v_order.created_by)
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
