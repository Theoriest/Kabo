-- Kabo — integration tables (M-Pesa, SMS)
-- ---------------------------------------------------------------
-- Infrastructure the M-Pesa STK and SMS Edge Functions write to.
-- The functions themselves are "ready and waiting": full contracts,
-- gated on credentials (see docs/integrations.md).
--
--   * payment_requests tracks every STK push (pending -> complete /
--     failed) so the callback can be validated against a real request
--     instead of trusting whatever Daraja sends.
--   * outbound_messages is the SMS log: what was sent, to whom, for
--     what, at what estimated cost — the budget control the scope
--     requires ("each SMS has a cost, so usage needs limits").

create table public.payment_requests (
  id                   uuid primary key default gen_random_uuid(),
  shop_id              uuid not null references public.shops (id) on delete cascade,
  -- What is being paid for. Both null = POS pre-payment (pay first,
  -- then create the sale with the M-Pesa reference).
  sale_id              uuid references public.sales (id) on delete set null,
  supply_order_id      uuid references public.supply_orders (id) on delete set null,
  -- Correlation id for the app's offline cart, for POS pre-payments.
  client_uuid          uuid,
  phone                text not null check (phone ~ '^\+[1-9][0-9]{6,14}$'),
  amount               numeric(12,2) not null check (amount > 0),
  status               text not null default 'pending'
                       check (status in ('pending', 'complete', 'failed', 'cancelled')),
  checkout_request_id  text,
  merchant_request_id  text,
  mpesa_receipt_number text,
  result_code          integer,
  result_desc          text,
  requested_by         uuid references auth.users (id) on delete set null,
  created_at           timestamptz not null default now(),
  updated_at           timestamptz not null default now(),
  constraint one_payment_target check (
    (sale_id is not null)::int + (supply_order_id is not null)::int <= 1
  )
);

comment on table public.payment_requests is
  'Every M-Pesa STK push. Callbacks are validated against pending rows — never trusted blindly.';

create unique index payment_requests_checkout_uidx
  on public.payment_requests (checkout_request_id)
  where checkout_request_id is not null;

create index payment_requests_shop_idx on public.payment_requests (shop_id, created_at desc);
create index payment_requests_client_uuid_idx on public.payment_requests (client_uuid)
  where client_uuid is not null;

drop trigger if exists payment_requests_set_updated_at on public.payment_requests;
create trigger payment_requests_set_updated_at
  before update on public.payment_requests
  for each row execute function public.set_updated_at();

create table public.outbound_messages (
  id             uuid primary key default gen_random_uuid(),
  shop_id        uuid not null references public.shops (id) on delete cascade,
  to_phone       text not null,
  body           text not null,
  purpose        text not null check (purpose in ('low_stock', 'daily_summary', 'custom')),
  provider       text not null default 'africastalking',
  provider_ref   text,
  status         text not null default 'queued'
                 check (status in ('queued', 'sent', 'failed')),
  cost_estimate  numeric(12,2) not null default 0,
  created_at     timestamptz not null default now()
);

comment on table public.outbound_messages is
  'SMS log for cost control and audit. Written by the sms-send / daily-summary functions.';

create index outbound_messages_shop_idx on public.outbound_messages (shop_id, created_at desc);

-- The message log is written by trusted functions only; rows are kept
-- forever (audit) and cannot be edited after the fact.
create or replace function public.block_message_mutation()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  raise exception 'outbound_messages is append-only';
end;
$$;

drop trigger if exists outbound_messages_immutable on public.outbound_messages;
create trigger outbound_messages_immutable
  before update or delete on public.outbound_messages
  for each row execute function public.block_message_mutation();

-- ----------------------------------------------------------------
-- Row-level security
-- ----------------------------------------------------------------
alter table public.payment_requests enable row level security;
alter table public.outbound_messages enable row level security;

-- Members see their shop's payment requests (POS polls STK status).
drop policy if exists "payment_requests_select_members" on public.payment_requests;
create policy "payment_requests_select_members"
  on public.payment_requests for select
  to authenticated
  using (public.is_member_of(shop_id));

drop policy if exists "outbound_messages_select_members" on public.outbound_messages;
create policy "outbound_messages_select_members"
  on public.outbound_messages for select
  to authenticated
  using (public.is_member_of(shop_id));

-- Loud rejection for edit attempts (default-deny would skip silently).
drop policy if exists "outbound_messages_update_rejected" on public.outbound_messages;
create policy "outbound_messages_update_rejected"
  on public.outbound_messages for update
  to authenticated
  using (true);

drop policy if exists "outbound_messages_delete_rejected" on public.outbound_messages;
create policy "outbound_messages_delete_rejected"
  on public.outbound_messages for delete
  to authenticated
  using (true);
