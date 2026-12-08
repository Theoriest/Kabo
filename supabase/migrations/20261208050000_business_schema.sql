-- Kabo — core business schema
-- ---------------------------------------------------------------
-- shops, members, products, stock_movements, sales, sale_items,
-- expenses, payments.
--
-- Design rules from the project scope:
--   * Stock is a ledger of movements (intake, sale, adjustment) — the
--     balance is always calculated, never stored, and always auditable.
--   * Movements are append-only: they are never edited or deleted, which
--     is also what makes offline sync conflict-free.
--   * Money is KES, stored as numeric(12,2); quantities are numeric(12,3)
--     so goods sold by weight (sugar by the kilo) work.

-- ----------------------------------------------------------------
-- 1. Enums
-- ----------------------------------------------------------------
create type public.shop_role as enum ('owner', 'attendant');

create type public.movement_type as enum ('intake', 'sale', 'adjustment');

create type public.payment_method as enum ('cash', 'mpesa', 'other');

create type public.sale_status as enum ('completed', 'voided');

-- ----------------------------------------------------------------
-- 2. Shops and membership
-- ----------------------------------------------------------------
create table public.shops (
  id          uuid primary key default gen_random_uuid(),
  name        text not null check (char_length(name) between 1 and 120),
  phone       text,
  kra_pin     text,               -- used on receipts and for tax guidance
  currency    text not null default 'KES',
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now()
);

comment on table public.shops is
  'A duka/kiosk/business using Kabo. All business data is scoped to a shop.';

create table public.members (
  id          uuid primary key default gen_random_uuid(),
  shop_id     uuid not null references public.shops (id) on delete cascade,
  user_id     uuid not null references auth.users (id) on delete cascade,
  role        public.shop_role not null default 'attendant',
  invited_by  uuid references auth.users (id) on delete set null,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now(),
  unique (shop_id, user_id)
);

comment on table public.members is
  'Which user belongs to which shop, and with what role (owner | attendant).';

create index members_user_id_idx on public.members (user_id);

-- A shop must always keep at least one owner.
create or replace function public.guard_member_owner()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  shop uuid;
  remaining_owners integer;
begin
  if tg_op = 'DELETE' then
    shop := old.shop_id;
    if old.role = 'owner' then
      select count(*) into remaining_owners
      from public.members m
      where m.shop_id = shop and m.role = 'owner' and m.id <> old.id;
      if remaining_owners = 0 then
        raise exception 'a shop must keep at least one owner';
      end if;
    end if;
    return old;
  end if;

  -- UPDATE: blocking demoting the last owner.
  if old.role = 'owner' and new.role <> 'owner' then
    select count(*) into remaining_owners
    from public.members m
    where m.shop_id = old.shop_id and m.role = 'owner' and m.id <> old.id;
    if remaining_owners = 0 then
      raise exception 'a shop must keep at least one owner';
    end if;
  end if;
  return new;
end;
$$;

drop trigger if exists members_guard_owner on public.members;
create trigger members_guard_owner
  before update or delete on public.members
  for each row execute function public.guard_member_owner();

-- ----------------------------------------------------------------
-- 3. Products (the catalogue)
-- ----------------------------------------------------------------
create table public.products (
  id             uuid primary key default gen_random_uuid(),
  shop_id        uuid not null references public.shops (id) on delete cascade,
  barcode        text,             -- EAN-13/UPC or QR content; null for loose goods
  name           text not null check (char_length(name) between 1 and 120),
  unit           text not null default 'piece',  -- piece | kg | litre | ...
  cost_price     numeric(12,2) not null default 0 check (cost_price >= 0),
  selling_price  numeric(12,2) not null check (selling_price >= 0),
  reorder_level  numeric(12,3) not null default 0 check (reorder_level >= 0),
  is_active      boolean not null default true,
  created_at     timestamptz not null default now(),
  updated_at     timestamptz not null default now()
);

comment on table public.products is
  'Shop catalogue. Stock level is derived from stock_movements, never stored here.';

create index products_shop_id_idx on public.products (shop_id);

-- One barcode maps to one product per shop.
create unique index products_shop_barcode_uidx
  on public.products (shop_id, barcode)
  where barcode is not null;

create index products_shop_name_idx on public.products (shop_id, lower(name));

-- ----------------------------------------------------------------
-- 4. Stock ledger (append-only)
-- ----------------------------------------------------------------
create table public.stock_movements (
  id             uuid primary key default gen_random_uuid(),
  shop_id        uuid not null references public.shops (id) on delete cascade,
  product_id     uuid not null references public.products (id) on delete cascade,
  movement_type  public.movement_type not null,
  -- Signed delta: intake +, sale -, adjustment +/-. Balance = sum(quantity).
  quantity       numeric(12,3) not null check (quantity <> 0),
  unit_cost      numeric(12,2),   -- snapshot at intake/sale, for profit per item
  note           text,
  sale_id        uuid,             -- FK added after sales table is created
  created_by     uuid references auth.users (id) on delete set null,
  created_at     timestamptz not null default now(),
  constraint intake_positive check (
    movement_type <> 'intake' or quantity > 0
  ),
  constraint sale_negative check (
    movement_type <> 'sale' or quantity < 0
  )
);

comment on table public.stock_movements is
  'Append-only stock ledger. Current stock of a product = sum(quantity).';

create index stock_movements_product_idx
  on public.stock_movements (product_id, created_at);
create index stock_movements_shop_idx on public.stock_movements (shop_id);
create index stock_movements_sale_idx on public.stock_movements (sale_id);

-- The ledger is immutable: rows are added, never edited or deleted.
-- (This is also what keeps offline sync conflict-free.)
create or replace function public.block_stock_movement_mutation()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  raise exception
    'stock_movements is append-only; deactivate the product instead of deleting it';
end;
$$;

drop trigger if exists stock_movements_immutable on public.stock_movements;
create trigger stock_movements_immutable
  before update or delete on public.stock_movements
  for each row execute function public.block_stock_movement_mutation();

-- ----------------------------------------------------------------
-- 5. Sales
-- ----------------------------------------------------------------
create table public.sales (
  id              uuid primary key default gen_random_uuid(),
  shop_id         uuid not null references public.shops (id) on delete cascade,
  receipt_number  bigint not null,
  sold_by         uuid references auth.users (id) on delete set null,
  sold_at         timestamptz not null default now(),
  total_amount    numeric(12,2) not null check (total_amount >= 0),
  status          public.sale_status not null default 'completed',
  mpesa_reference text,            -- typed in by hand until Daraja go-live
  client_uuid     uuid,            -- offline sync idempotency key
  created_at      timestamptz not null default now(),
  unique (shop_id, receipt_number)
);

comment on table public.sales is
  'One row per completed sale. Written only by create_sale() so stock stays consistent.';

-- client_uuid makes replayed offline sales idempotent.
create unique index sales_client_uuid_uidx
  on public.sales (client_uuid)
  where client_uuid is not null;

create index sales_shop_sold_at_idx on public.sales (shop_id, sold_at desc);

-- Deferred from stock_movements (which is created earlier in this file).
alter table public.stock_movements
  add constraint stock_movements_sale_fk
  foreign key (sale_id) references public.sales (id) on delete set null;

-- After creation, only the M-Pesa reference may be edited (the pilot types
-- references in by hand); everything else is immutable.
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
     or new.client_uuid is distinct from old.client_uuid then
    raise exception 'only mpesa_reference can be updated on a sale';
  end if;
  return new;
end;
$$;

drop trigger if exists sales_guard_update on public.sales;
create trigger sales_guard_update
  before update on public.sales
  for each row execute function public.guard_sales_update();

create table public.sale_items (
  id            uuid primary key default gen_random_uuid(),
  sale_id       uuid not null references public.sales (id) on delete cascade,
  shop_id       uuid not null references public.shops (id) on delete cascade,
  product_id    uuid not null references public.products (id) on delete restrict,
  quantity      numeric(12,3) not null check (quantity > 0),
  unit_price    numeric(12,2) not null check (unit_price >= 0),
  unit_cost     numeric(12,2) not null default 0 check (unit_cost >= 0),
  line_total    numeric(12,2) generated always as (
                  round(quantity * unit_price, 2)
                ) stored,
  line_profit   numeric(12,2) generated always as (
                  round(quantity * (unit_price - unit_cost), 2)
                ) stored
);

comment on table public.sale_items is
  'Line items of a sale. unit_cost is snapshotted so profit per item is known even when prices change later.';

create index sale_items_sale_idx on public.sale_items (sale_id);
create index sale_items_product_idx on public.sale_items (product_id);

-- ----------------------------------------------------------------
-- 6. Payments
-- ----------------------------------------------------------------
create table public.payments (
  id          uuid primary key default gen_random_uuid(),
  sale_id     uuid not null references public.sales (id) on delete cascade,
  shop_id     uuid not null references public.shops (id) on delete cascade,
  method      public.payment_method not null,
  amount      numeric(12,2) not null check (amount > 0),
  reference   text,               -- M-Pesa code etc.
  paid_at     timestamptz not null default now(),
  created_at  timestamptz not null default now()
);

comment on table public.payments is
  'Money received for a sale. One row for now (cash or M-Pesa); the table supports split payments later.';

create index payments_sale_idx on public.payments (sale_id);
create index payments_shop_paid_at_idx on public.payments (shop_id, paid_at desc);

-- ----------------------------------------------------------------
-- 7. Expenses
-- ----------------------------------------------------------------
create table public.expenses (
  id           uuid primary key default gen_random_uuid(),
  shop_id      uuid not null references public.shops (id) on delete cascade,
  category     text not null check (char_length(category) between 1 and 60),
  description  text,
  amount       numeric(12,2) not null check (amount > 0),
  incurred_on  date not null default current_date,
  recorded_by  uuid references auth.users (id) on delete set null,
  created_at   timestamptz not null default now(),
  updated_at   timestamptz not null default now()
);

comment on table public.expenses is
  'Money going out (rent, transport, stock, utilities, wages...). Feeds the P&L.';

create index expenses_shop_incurred_idx on public.expenses (shop_id, incurred_on desc);

-- ----------------------------------------------------------------
-- 8. updated_at maintenance
-- ----------------------------------------------------------------
drop trigger if exists shops_set_updated_at on public.shops;
create trigger shops_set_updated_at
  before update on public.shops
  for each row execute function public.set_updated_at();

drop trigger if exists members_set_updated_at on public.members;
create trigger members_set_updated_at
  before update on public.members
  for each row execute function public.set_updated_at();

drop trigger if exists products_set_updated_at on public.products;
create trigger products_set_updated_at
  before update on public.products
  for each row execute function public.set_updated_at();

drop trigger if exists expenses_set_updated_at on public.expenses;
create trigger expenses_set_updated_at
  before update on public.expenses
  for each row execute function public.set_updated_at();
