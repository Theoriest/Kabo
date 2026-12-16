# Kabo Database Schema

The Kabo back end is Supabase's built-in Postgres. This document describes
the tables, relationships, security model and database functions. The
source of truth is the migrations in [`supabase/migrations/`](../supabase/migrations/):

| Migration | Contents |
|---|---|
| `20261208044956_auth_profiles_roles.sql` | `profiles`, roles, JWT claims hook |
| `20261208050000_business_schema.sql` | shops, members, products, stock_movements, sales, sale_items, payments, expenses |
| `20261208050100_rls_policies.sql` | row-level security and membership helpers |
| `20261208050200_business_functions.sql` | create_shop, create_sale, record_stock_movement, pnl, product_stock |
| `20261210000000_stock_crud_support.sql` | product_stock_history, product update guard, delete_product |
| `20261210000001_guard_payment_updates.sql` | payment rows: reference-only updates |
| `20261210010000_receipts_and_templates.sql` | receipts, receipt_templates, issue_receipt (see [receipts.md](receipts.md)) |
| `20261210020000_supply_orders.sql` | supply_orders, supply_order_items, supply documents (see [supply-orders.md](supply-orders.md)) |
| `20261210020001_supply_order_functions.sql` | supply lifecycle RPCs, balances view, payer-visible payments |
| `20261210030000_credit_schema.sql` | customers, credit_repayments (append-only), sales.customer_id |
| `20261210030001_credit_functions.sql` | credit sales, record_repayment, statements/balances (see [credit.md](credit.md)) |
| `20261210040000_integration_tables.sql` | payment_requests (STK audit), outbound_messages (SMS cost log) — see [integrations.md](integrations.md) |
| `20261211000000_storage_buckets.sql` | storage buckets + shop-scoped object policies (see [deployment.md](deployment.md)) |
| `20261211010000_permission_tightening.sql` | expenses + pnl owner-only (see [permissions.md](permissions.md)) |
| `20261216000000_attendant_invites.sql` | `attendant_invites`, atomic `consume_attendant_invite()` (see [auth-api.md](auth-api.md)) |

Apply with `supabase db reset` (local) — it runs migrations then
[`supabase/seed.sql`](../supabase/seed.sql).

## Entity overview

```
auth.users ──1:1── profiles (role: owner | attendant)
    │
    │ 1:N
    ▼
 members ────── N:1 ────── shops ──1:N── products ──1:N── stock_movements (ledger)
 (shop_role)                 │                              ▲
                             │                              │ signed quantity
                             ├──1:N── expenses               │ intake + / sale − / adjustment ±
                             │
                             └──1:N── sales ──1:N── sale_items
                                        │  (unit_price, unit_cost snapshot)
                                        └──1:N── payments (cash | mpesa | other)
```

## Tables

### `profiles`
One row per auth user, created automatically by a trigger on signup.

| Column | Type | Notes |
|---|---|---|
| `id` | uuid PK → `auth.users` | |
| `email`, `full_name`, `phone` | text | contact details |
| `role` | `owner` \| `attendant` | app-wide role; changes blocked except for privileged services |
| `created_at`, `updated_at` | timestamptz | |

### `shops`
A duka/kiosk/business. Everything else is scoped to a shop.

| Column | Type | Notes |
|---|---|---|
| `id` | uuid PK | |
| `name` | text | 1–120 chars |
| `phone`, `kra_pin` | text | KRA PIN used on receipts/tax guidance |
| `currency` | text | default `KES` |

### `members`
Which user belongs to which shop and with what role.

| Column | Type | Notes |
|---|---|---|
| `shop_id`, `user_id` | uuid | unique together; cascade on delete |
| `role` | `shop_role` enum | `owner` \| `attendant` |
| `invited_by` | uuid → `auth.users` | |

A trigger guarantees a shop always keeps at least one owner.

### `attendant_invites`
Single-use attendant invite codes issued by shop owners (see
[auth-api.md](auth-api.md)). RLS enabled with **no policies** — like a
secrets table, only the service role (Edge Functions) reads or writes it.

| Column | Type | Notes |
|---|---|---|
| `id` | uuid PK | |
| `shop_id` | uuid → `shops` | cascade on delete |
| `invited_by` | uuid → `auth.users` | the issuing owner |
| `email` | text | invitee address the code is bound to; redemption must match |
| `code_hash` | text unique | SHA-256 hex of the code — plaintext is never stored |
| `expires_at` | timestamptz | 7 days from issue |
| `used_at` | timestamptz | set atomically by `consume_attendant_invite()` |

`consume_attendant_invite(p_code_hash, p_email)` is a single atomic
`UPDATE … RETURNING` (security definer, granted to `service_role`
only): it marks `used_at` and returns the invitation exactly once —
two racing redemptions can never both win. Empty result means
"invalid, used, expired or wrong email", deliberately indistinguishable.

### `products`
Catalogue. **Stock level is never stored here** — it is derived from the
movement ledger (see `product_stock` view).

| Column | Type | Notes |
|---|---|---|
| `shop_id` | uuid → `shops` | |
| `barcode` | text | EAN-13/UPC/QR; unique per shop; null for loose goods (sugar by the kilo) |
| `name`, `unit` | text | `piece`, `kg`, `litre`, … |
| `cost_price`, `selling_price` | numeric(12,2) | KES |
| `reorder_level` | numeric(12,3) | drives low-stock alerts |
| `is_active` | boolean | deactivate instead of deleting (the ledger keeps history) |

### `stock_movements` — the append-only stock ledger
The heart of the design: stock is a ledger of movements, so the balance is
always calculated and auditable. Rows are **never edited or deleted** —
this is what makes offline sync conflict-free.

| Column | Type | Notes |
|---|---|---|
| `product_id`, `shop_id` | uuid | |
| `movement_type` | enum | `intake` \| `sale` \| `adjustment` |
| `quantity` | numeric(12,3) | **signed delta**: intake `+`, sale `−`, adjustment `±` |
| `unit_cost` | numeric(12,2) | cost snapshot, for profit per item |
| `sale_id` | uuid | set for sale movements |
| `created_by` | uuid | user who caused it |

Current stock of a product = `sum(quantity)`, exposed as
`stock_balance(product_id)` and the `product_stock` view
(`on_hand`, `low_stock`).

### `sales` and `sale_items`
One row per sale with its lines. Written **only** by `create_sale()`, so a
sale and its stock deduction can never drift apart.

| `sales` | Notes |
|---|---|
| `receipt_number` | sequential per shop |
| `sold_by`, `sold_at` | who sold, when |
| `total_amount` | KES |
| `status` | `completed` \| `voided` |
| `mpesa_reference` | typed in by hand until Daraja go-live; the only updatable column |
| `client_uuid` | offline-sync idempotency key: replaying a queued sale is a no-op |

| `sale_items` | Notes |
|---|---|
| `quantity`, `unit_price` | what was sold |
| `unit_cost` | **snapshotted** cost, so profit per item is answerable later |
| `line_total`, `line_profit` | generated columns (`qty × price`, `qty × (price − cost)`) |

### `payments`
Money received for a sale (`cash` \| `mpesa` \| `other`), with an optional
reference. The table supports split payments (e.g. part cash, part M-Pesa)
even though the MVP records one payment per sale.

### `expenses`
Money going out: `category` (rent, transport, utilities, wages…),
`amount`, `incurred_on`. Feeds the P&L.

## Security model (row-level security)

Membership helpers (SECURITY DEFINER, so policies don't recurse):
`is_member_of(shop_id)`, `is_owner_of(shop_id)`.

| Table | SELECT | INSERT | UPDATE | DELETE |
|---|---|---|---|---|
| `shops` | member | via `create_shop()` | owner | owner |
| `members` | self or same-shop member | owner | owner | owner or self |
| `products` | member | member | member | owner |
| `stock_movements` | member | via functions only | rejected (append-only) | rejected (append-only) |
| `sales` | member | via `create_sale()` | member (only `mpesa_reference`) | — |
| `sale_items` | member | via `create_sale()` | — | — |
| `payments` | member | via `create_sale()` | member | — |
| `expenses` | member | member | member | owner |
| `profiles` | self (+ GoTrue for JWT hook) | trigger | self (role changes blocked) | — |

Additional rules enforced by triggers:

- nobody can change their `profiles.role` (no self-escalation to owner);
- `stock_movements` rejects every edit and delete loudly;
- `sales` accepts updates to `mpesa_reference` only;
- a shop can never lose its last owner.

## Database functions (RPC)

Exposed via PostgREST as `POST /rest/v1/rpc/<name>` and callable from the
Edge Functions. Each call is **one atomic database transaction**.

| Function | Purpose |
|---|---|
| `create_shop(name, owner_user_id?, phone?, kra_pin?)` | creates a shop and the owner membership together; app calls can only create a shop for themselves |
| `record_stock_movement(shop_id, product_id, type, quantity, unit_cost?, note?)` | stock intake and manual adjustments (adjustments are owner-only, never negative-stock) |
| `create_sale(shop_id, items[], payment_method, mpesa_reference?, client_uuid?, sold_at?)` | **the atomic sale**: validates stock, locks products against overselling, writes sale + items + ledger + payment, returns receipt number; a replayed `client_uuid` returns the original sale |
| `pnl(shop_id, from, to)` | profit & loss over a period: revenue, COGS, gross profit, expenses, net profit |
| `stock_balance(product_id)` | derived stock level |
| `product_stock` (view) | products with `on_hand` and `low_stock` flags |

`create_sale` items look like:

```json
[{ "product_id": "…", "quantity": 2, "unit_price": 150 }]
```

`unit_price` is optional (defaults to the product's selling price) and the
cost is always snapshotted from the product at sale time.

## Demo data

`supabase/seed.sql` builds "Mama Njeri's Duka" (fixed UUIDs for tests):

| Login | Password | Role |
|---|---|---|
| `owner@demo.kabo.test` | `demopass123` | owner |
| `attendant@demo.kabo.test` | `demopass123` | attendant |

Five products, stock intake, two sales (cash + M-Pesa `SGH7K2LM9P`) and
two expenses (rent, transport).

## Verifying

```bash
supabase db reset     # migrations + seed
./scripts/smoke-db.sh # 20 assertions: sales, ledger, RLS, P&L, roles
```
