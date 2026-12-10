-- Kabo — credit (the duka book)
-- ---------------------------------------------------------------
-- A customer walks in, fills a basket, and sometimes pays later —
-- "loan" in the shop owner's words means shop credit: the customer
-- owes the shop and repays in instalments (cash or M-Pesa reference).
--
-- Model:
--   * `customers` are per shop (name, phone) — personal data, kept
--     minimal for the Kenya Data Protection Act.
--   * A credit sale is a normal sale (ledger + items + receipt) with
--     NO payment row: the balance is derived from sale total minus
--     what was paid back.
--   * `credit_repayments` record money coming back; every repayment
--     issues an immutable repayment-slip receipt.
--   * Outstanding balances are derived, never stored.

create table public.customers (
  id          uuid primary key default gen_random_uuid(),
  shop_id     uuid not null references public.shops (id) on delete cascade,
  name        text not null check (char_length(name) between 1 and 120),
  phone       text,
  notes       text,
  created_by  uuid references auth.users (id) on delete set null,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now()
);

comment on table public.customers is
  'Shop customers who buy on credit. Scoped to one shop (personal data).';

create index customers_shop_idx on public.customers (shop_id);
create unique index customers_shop_phone_uidx
  on public.customers (shop_id, phone)
  where phone is not null;

drop trigger if exists customers_set_updated_at on public.customers;
create trigger customers_set_updated_at
  before update on public.customers
  for each row execute function public.set_updated_at();

create table public.credit_repayments (
  id          uuid primary key default gen_random_uuid(),
  shop_id     uuid not null references public.shops (id) on delete cascade,
  customer_id uuid not null references public.customers (id) on delete restrict,
  sale_id     uuid references public.sales (id) on delete set null,
  amount      numeric(12,2) not null check (amount > 0),
  method      public.payment_method not null,
  reference   text,
  recorded_by uuid references auth.users (id) on delete set null,
  created_at  timestamptz not null default now()
);

comment on table public.credit_repayments is
  'Money paid back against credit sales. Immutable: corrections are new rows.';

create index credit_repayments_customer_idx on public.credit_repayments (customer_id);
create index credit_repayments_sale_idx on public.credit_repayments (sale_id);
create index credit_repayments_shop_idx on public.credit_repayments (shop_id, created_at desc);

-- Repayments are a ledger too: written once, never edited.
create or replace function public.block_repayment_mutation()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  raise exception 'credit_repayments is append-only; record a new repayment instead';
end;
$$;

drop trigger if exists credit_repayments_immutable on public.credit_repayments;
create trigger credit_repayments_immutable
  before update or delete on public.credit_repayments
  for each row execute function public.block_repayment_mutation();

-- Receipts of type 'repayment' now link to customers.
alter table public.receipts
  add constraint receipts_customer_fk
  foreign key (customer_id) references public.customers (id) on delete set null;

-- ----------------------------------------------------------------
-- 1. Sale links to the customer (nullable: anonymous POS sales)
-- ----------------------------------------------------------------
-- restrict: a customer with any sale history is kept forever (duka
-- book integrity); only never-used customers can be deleted.
alter table public.sales
  add column customer_id uuid references public.customers (id) on delete restrict;
create index sales_customer_idx on public.sales (customer_id);
