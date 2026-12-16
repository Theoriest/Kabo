# Kabo API Endpoints

The complete backend contract for the Kabo PWA — every operation the
app needs, grouped by journey. Everything below is **implemented and
tested** on the Supabase backend; this document is the single reference
the front-end builds against.

Two surfaces:

| Surface | Base URL | Used for |
|---|---|---|
| **PostgREST + RPC** | `{SUPABASE_URL}/rest/v1` | data reads/writes and business operations (RLS + SQL functions) |
| **Edge Functions** | `{SUPABASE_URL}/functions/v1` | auth documents, rendering, M-Pesa, SMS, AI |

## Conventions

- **Headers** on every request:
  `apikey: {SUPABASE_ANON_KEY}`, `Authorization: Bearer {access_token}`
  (except signup/login/callback), `Content-Type: application/json`.
- **Auth envelope** (Edge Functions):
  `{ "ok": true, "data": … }` / `{ "ok": false, "error": { "code", "message" } }`.
- **PostgREST/RPC** returns rows or JSON directly; raised SQL exceptions
  come back as `{ "message", "code": "P0001" }` — the messages are
  written to be user-displayable (EN; translate to SW in the app).
- **Paging**: `?limit=&offset=&order=` on table reads; `select=` picks
  columns (`max_rows: 1000` server-side).
- **Idempotency**: every sale carries `client_uuid`; replaying a queued
  offline operation is a no-op (`"replayed": true`).
- **Roles**: `owner` / `attendant` — the authoritative matrix lives in
  [`docs/permissions.md`](permissions.md) (who may call what, and where
  it is enforced).
- **Errors** worth special handling: `401` re-login, `503 *_disabled`
  integration not yet activated, `insufficient stock` / `exceeds the
  outstanding balance` → show message on screen.

---

## 1. Accounts & sessions — `functions/v1`

See [`docs/auth-api.md`](auth-api.md) for full payloads.

| Method & path | Purpose |
|---|---|
| `POST /signup` | create account — **uniform 201**, no session (chain into `/login`). Owner: optional `shop_name` → shop + owner membership; attendant: `invite_code` required |
| `POST /login` | email+password (active); phone+OTP (ready and waiting) |
| `POST /logout` | revoke session |
| `POST /change-password` | rotate own password (verifies the current one first) |
| `POST /invite-attendant` | **owner** issues a one-time attendant invite code (shown once) |
| `POST /phone-2fa` | `status` / `enroll` / `challenge` / `verify` / `unenroll` |

## 2. Catalogue & stock

See [`docs/stock-crud.md`](stock-crud.md) for the full CRUD rules.

| Method & path | Who | Purpose |
|---|---|---|
| `GET /rest/v1/product_stock` | member | products + `on_hand` + `low_stock`; filters `?barcode=eq.X`, `?low_stock=is.true`, `?name=ilike.*ugali*` |
| `GET /rest/v1/product_stock_history` | member | ledger with `running_on_hand`; filters by product, type, date |
| `GET /rest/v1/products` | member | raw catalogue rows |
| `POST /rest/v1/products` | member | add product (barcode scan) |
| `PATCH /rest/v1/products?id=eq.X` | member/owner | name, unit, reorder_level (member); prices, barcode, is_active (**owner**) |
| `POST /rest/v1/rpc/record_stock_movement` | member/owner | **intake** (member) / **adjustment** (owner) |
| `POST /rest/v1/rpc/delete_product` | owner | hard delete (zero movements only) |

## 3. POS — the counter sale

| Method & path | Purpose |
|---|---|
| `POST /rest/v1/rpc/create_sale` | the atomic sale: items, payment method `cash`/`mpesa`/`other`/`credit`, `client_uuid`, `p_customer_id` |

```json
{ "p_shop_id": "…", "p_items": [{ "product_id": "…", "quantity": 2 }],
  "p_payment_method": "mpesa", "p_mpesa_reference": "SGH7K2LM9P",
  "p_client_uuid": "…", "p_customer_id": null }
```

Response: `sale_id`, `receipt_number`, `total_amount`, `payment_status`,
`receipt_id`, `document_number`, `replayed`.

| Method & path | Purpose |
|---|---|
| `GET /rest/v1/sales` | sale history (`?sold_at=gte.…`, `?customer_id=eq.X`) |
| `GET /rest/v1/sale_items?sale_id=eq.X` | receipt lines (with `line_total`, `line_profit`) |
| `PATCH /rest/v1/sales?id=eq.X` | **only** `mpesa_reference` (type the M-Pesa code in later) |

**Counter flow** (customer with a basket): search per item
(`product_stock?barcode=` / `?name=ilike.`) → build the cart client-side
→ payment:
- cash → `create_sale` with `cash` (done),
- M-Pesa → `mpesa-stk` (below), poll `status`, then `create_sale` with
  the receipt reference,
- loan/credit → `create_sale` with `credit` + `customer_id` (section 4).

## 4. Customers & credit (duka book)

| Method & path | Who | Purpose |
|---|---|---|
| `GET/POST /rest/v1/customers`, `PATCH ?id=eq.X` | member | customer list (name, phone) |
| `DELETE /rest/v1/customers?id=eq.X` | owner | only customers without history |
| `POST /rest/v1/rpc/record_repayment` | member | collect money (allocated to a sale or general) |
| `POST /rest/v1/rpc/customer_statement` | member | totals + per-sale balances + repayments |
| `GET /rest/v1/rpc/customer_balance` | member | what one customer owes |
| `GET /rest/v1/customer_balances` | member | everyone's balance (duka book screen) |

## 5. Supply orders (shop-to-shop)

See [`docs/supply-orders.md`](supply-orders.md).

| Method & path | Who | Purpose |
|---|---|---|
| `POST /rest/v1/rpc/create_supply_order` | member | draft invoice from own catalogue → returns `qr_token` |
| `POST /rest/v1/rpc/issue_supply_order` | member | stock out + `supply_invoice` receipt + QR ready |
| `POST /rest/v1/rpc/resolve_supply_order` | member | **QR scan** → binds the shop, returns invoice lines |
| `POST /rest/v1/rpc/accept_supply_order` | member | per-line intake + supplier sale + `supply_grn` receipt |
| `POST /rest/v1/rpc/reject_supply_order` | member | everything returns to the supplier |
| `POST /rest/v1/rpc/pay_supply_order` | **owner** | pay (cash / M-Pesa reference; STK later writes the same rows) |
| `POST /rest/v1/rpc/delete_supply_order` | owner | discard drafts |
| `GET /rest/v1/supply_order_balances` | both shops | paid / outstanding per order |
| `GET /rest/v1/supply_orders`, `GET /rest/v1/supply_order_items` | both shops | order history |

## 6. Receipts & templates

See [`docs/receipts.md`](receipts.md).

| Method & path | Who | Purpose |
|---|---|---|
| `GET /rest/v1/receipts` | member | issued documents (filter by `receipt_type`, `sale_id`, …) |
| `GET/POST /rest/v1/receipt_templates`, `PATCH`, `DELETE` | owner | layout management (`config`, `paper_width_mm`, `language`) |
| `POST functions/v1/receipt-render` | member | `{ receipt_id, format: "html" \| "escpos" \| "pdf" }` |

## 7. Payments (M-Pesa)

See [`docs/integrations.md`](integrations.md).

| Method & path | Purpose |
|---|---|
| `POST functions/v1/mpesa-stk` | STK push (pre-payment or for a sale/supply order; owner for suppliers) |
| `POST functions/v1/mpesa-stk {action:"status"}` | poll until `complete` |
| `GET /rest/v1/payment_requests` | request audit for the shop |

## 8. SMS & summaries

| Method & path | Purpose |
|---|---|
| `POST functions/v1/sms-send` | free text or `event: "low_stock" \| "daily_summary"`; `dry_run` previews |
| `POST functions/v1/daily-summary` | end-of-day summaries (user token or cron secret) |
| `GET /rest/v1/outbound_messages` | SMS log (cost review) |

## 9. AI assistant

| Method & path | Purpose |
|---|---|
| `POST functions/v1/ai-assistant` | `{ question, lang }` → `{ answer, sources, disclaimer }` |

## 10. Reports

| Method & path | Purpose |
|---|---|
| `POST /rest/v1/rpc/pnl` | `{ p_shop_id, p_from, p_to }` → revenue, COGS, gross, expenses, net |
| `GET /rest/v1/product_stock?low_stock=is.true` | low-stock alert list |
| `GET /rest/v1/customer_balances` | outstanding credit |
| `GET /rest/v1/supply_order_balances` | supplier account |

---

## Journey maps

**Counter sale (cash)** — `product_stock` search → `create_sale`
(cash, `client_uuid`) → `receipt-render` (escpos) → print.

**Counter sale (M-Pesa STK)** — cart → `mpesa-stk` → poll
`mpesa-stk status` → `create_sale` (mpesa + reference) → print.

**Counter sale (credit)** — `customers` (create/find) → `create_sale`
(credit + customer) → later `record_repayment` → `receipt-render`
(repayment slip).

**Supplier delivery** — supplier: `create_supply_order` →
`issue_supply_order` → shows QR. Shop: scan → `resolve_supply_order` →
check package → `accept_supply_order` (per-line) → `pay_supply_order`
(owner) → `supply_grn` + invoice printable.

**End of day** — `daily-summary` (scheduled) + `pnl` dashboard +
`outbound_messages` cost check.

## Offline sync notes (PWA)

- Queue writes with client-generated `client_uuid`s in IndexedDB;
  `create_sale` and friends replay safely (`replayed: true`).
- Reads can be cached; stock levels always come from
  `product_stock` (derived, never stale-cached for checkout).
- Scans that fail offline fall back to manual search/entry (scope).

## What is not exposed (deliberately)

- Direct writes to `stock_movements`, `sales`, `sale_items`, `payments`,
  `receipts`, `credit_repayments` — all through the RPCs above.
- Service-role key — server-side only, never in the PWA.
- Supplier internals: a shop sees only the invoice lines of its own
  orders, never the supplier's catalogue, costs or other sales.
