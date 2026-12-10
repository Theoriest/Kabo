# Kabo Stock CRUD Operations

Definition of every operation that affects the stock tables — the
`stock_movements` ledger and the `products` catalogue it feeds — in
preparation for the stock API endpoints. The future endpoints map to
**PostgREST + RPC** (the PWA calls these through supabase-js; Edge
Functions stay reserved for M-Pesa, SMS and the AI proxy).

The last section explains the **security implications** of letting the
database handle these CRUD operations directly.

## The stock model in one paragraph

Stock level is never stored: it is `sum(quantity)` over the append-only
`stock_movements` ledger. Writes are therefore not "updates to a stock
number" but **new ledger entries**. This shapes the whole CRUD surface:
Create is dominant, Update means *compensating correction*, and Delete
of history is impossible by design.

## Operation map

| Op | Operation | Transport (API endpoint) | Who |
|---|---|---|---|
| C | Add product to catalogue | `POST /rest/v1/products` | member |
| C | Record stock intake | `POST /rest/v1/rpc/record_stock_movement` | member |
| C | Make a sale (implicit `sale` movement) | `POST /rest/v1/rpc/create_sale` | member |
| R | List products with stock | `GET /rest/v1/product_stock` | member |
| R | Read one product's balance | `GET /rest/v1/product_stock?product_id=eq.X` | member |
| R | Stock movement history (audit) | `GET /rest/v1/product_stock_history` | member |
| R | Low-stock list | `GET /rest/v1/product_stock?low_stock=is.true` | member |
| U | Correct stock (adjustment) | `POST /rest/v1/rpc/record_stock_movement` (type `adjustment`) | **owner** |
| U | Change price / barcode / active flag | `PATCH /rest/v1/products?id=eq.X` | **owner** |
| U | Change name / unit / reorder level | `PATCH /rest/v1/products?id=eq.X` | member |
| D | Archive product (the normal "delete") | `PATCH /rest/v1/products?id=eq.X` `{"is_active":false}` | **owner** |
| D | Hard-delete product | `POST /rest/v1/rpc/delete_product` | **owner**, only with zero movements |
| D | Delete stock history | — **not possible by design** | — |

All requests carry the user's JWT
(`Authorization: Bearer <access_token>` + `apikey: <anon key>`).
Row-level security scopes every read and write to the caller's shop.

---

## C — Create operations

### C1. Add a product

```bash
POST /rest/v1/products
{ "shop_id": "…", "barcode": "6001240100099", "name": "Sugar 1kg",
  "unit": "kg", "cost_price": 120, "selling_price": 150, "reorder_level": 5 }
```

- Any member may add products (new barcodes arrive with stock).
- Validation: name 1–120 chars; prices ≥ 0; one barcode per shop
  (duplicate → `409` / `duplicate key value violates unique constraint`).
- Response: `201`, the created row.

### C2. Record stock intake

```bash
POST /rest/v1/rpc/record_stock_movement
{ "p_shop_id": "…", "p_product_id": "…", "p_movement_type": "intake",
  "p_quantity": 20, "p_unit_cost": 120, "p_note": "Wholesale delivery" }
```

```js
// supabase-js
const { data } = await supabase.rpc("record_stock_movement", {
  p_shop_id, p_product_id, p_movement_type: "intake",
  p_quantity: 20, p_unit_cost: 120,
});
```

- Validation: quantity must be positive; product must exist, be active
  and belong to the shop; `unit_cost` defaults to the product's cost.
- Response:

```json
{ "movement_id": "…", "product_id": "…", "quantity": "20",
  "on_hand": "35.000" }
```

- Errors: `not a member of this shop`, `product not found in this shop`,
  `intake quantity must be positive`.

### C3. Make a sale

`create_sale()` writes the `sale`, its `sale_items`, the negative
`sale` ledger movements and the `payment` in **one transaction** — see
[`docs/database.md`](database.md). Stock here is the movement rows it
creates; the API contract lives with the POS work.

## R — Read operations

### R1. Products with derived stock

```bash
GET /rest/v1/product_stock?shop_id=eq.{shop}&order=name&limit=50&offset=0
GET /rest/v1/product_stock?low_stock=is.true          # low-stock alerts
GET /rest/v1/product_stock?barcode=eq.6001240100011   # scanner lookup
```

Response rows include `on_hand` and `low_stock` (derived, never stored).
Standard PostgREST paging: `limit`/`offset`, ordering and column
selection via `select=`.

### R2. Stock movement history (the audit trail)

```bash
GET /rest/v1/product_stock_history?product_id=eq.X&order=created_at.desc&limit=20
GET /rest/v1/product_stock_history?shop_id=eq.S&movement_type=eq.intake
GET /rest/v1/product_stock_history?created_at=gte.2026-12-01
```

Each row is a ledger entry plus `running_on_hand` — what was on the
shelf after it — so "why is stock at X?" is one query. This read-only
view is what makes the ledger auditable for lenders and the KRA.

## U — Update operations

### U1. Correct stock (adjustment)

The ledger is append-only, so "updating stock" is a **compensating
entry**, never an edit:

```bash
POST /rest/v1/rpc/record_stock_movement
{ "p_shop_id": "…", "p_product_id": "…", "p_movement_type": "adjustment",
  "p_quantity": -2, "p_note": "Breakage" }
```

- **Owner only.** Negative adjustments cannot push stock below zero.
- Response: same shape as intake, with the new `on_hand`.

### U2. Maintain the product

```bash
PATCH /rest/v1/products?id=eq.X
```

| Field | Who may change it |
|---|---|
| `name`, `unit`, `reorder_level` | member (attendant keeps the catalogue tidy) |
| `selling_price`, `cost_price`, `barcode`, `is_active` | **owner only** |

Attendants "sell and take in stock" (project scope) — money fields and
catalogue identity are owner territory. A wrong-column attempt returns
`only shop owners can change product prices, barcode or active status`.

## D — Delete operations

### D1. Archive (the everyday delete)

```bash
PATCH /rest/v1/products?id=eq.X  { "is_active": false }
```

Owner only. Archived products disappear from selling/intake but keep
their full history — the pattern lenders and auditors expect.

### D2. Hard delete

```bash
POST /rest/v1/rpc/delete_product  { "p_product_id": "…" }
```

Owner only, and only when the product has **zero** ledger entries:

```json
{ "deleted": true, "product_id": "…" }
```

Error when history exists:
`product has 4 stock movement(s); archive it (is_active = false) instead of deleting`.

### D3. Stock history is never deletable

`DELETE /rest/v1/stock_movements` is rejected with
`stock_movements is append-only` — by trigger, for everyone, including
server-side callers. This immutability is what makes offline sync
conflict-free (queued operations only ever *add* rows) and the books
auditable.

---

## Cross-cutting rules

- **Idempotency for offline sync**: every write the POS queues gets a
  `client_uuid`; replaying a queued sale is a no-op
  (`create_sale` returns `"replayed": true`). Intake/adjustment RPC
  calls should be queued the same way in the PWA.
- **Errors** come back as PostgREST/RPC errors
  (`{ "message": "…", "code": "P0001" }` for raised exceptions,
  `23xxx` constraint codes). The endpoint layer should translate these
  to the app's envelope; the messages above are written to be
  user-displayable in English/Swahili.
- **Ordering & concurrency**: `create_sale` locks product rows and
  uses per-shop advisory locks, so two tills cannot oversell the same
  stock or mint duplicate receipt numbers.

## Security implications of database-handled CRUD

Putting the CRUD in the database (PostgREST + RPC) instead of Edge
Functions means **the database is the security boundary**. What that
entails:

1. **Enforcement travels with the data.** RLS policies, trigger guards
   (`guard_product_update`, append-only ledger, payment/sale update
   guards) and CHECK/unique constraints are evaluated by Postgres on
   every statement. There is no API layer to forget to validate in, and
   no way for a client to bypass them — a buggy or hostile frontend
   runs the same code path as the app.
2. **The anon key is public by design — and safe to publish.** Clients
   hold the anon key plus a user JWT. For `anon` (no JWT) every table is
   default-deny: all policies are scoped to `authenticated` users who
   are members of the shop. Read exposure is limited to the caller's own
   shop, so a leaked token cannot exfiltrate other shops' books.
3. **`SECURITY DEFINER` functions are the sharp edge.** `create_sale`,
   `record_stock_movement`, `delete_product` etc. run as the schema
   owner and bypass RLS internally — which is exactly why each one
   re-derives membership and role from `members` at the top and refuses
   to act otherwise. Their `EXECUTE` grant is revoked from `public` and
   `anon`. Any new RPC must follow this pattern or it becomes a hole.
4. **JWT claims are hints, not truth.** The `app_role` claim (added by
   the custom access token hook) is convenient for the client, but
   functions never trust it for authorisation — they look the caller up
   in `members`. The trigger guards likewise re-check
   `auth.uid()`/membership rather than reading the claim.
5. **The service-role key is the master key.** It bypasses RLS and
   (intentionally) the user-facing trigger guards — the guards let
   non-JWT callers through for migrations and Edge Function admin work.
   It must never reach the PWA, a repo or a log; keep it in Edge
   Function secrets / `.env` only.
6. **Validation is layered and cannot drift from the data.** Request
   shape checks live in the future endpoint layer (cheap, fast feedback),
   but correctness (prices ≥ 0, positive intake, no negative stock,
   unique barcodes, append-only) is enforced where the data lives, so
   even direct psql access can't write an inconsistent book.
7. **What the database does *not* give you.** Rate limiting, bot/abuse
   protection and request-size limits stay at the edge (Kong/PostgREST
   config: `max_rows`, timeouts), and anything expensive to compute
   should be checked against them. Business logic in SQL is also harder
   to unit-test than TypeScript — mitigated here by
   `scripts/smoke-stock.sh` and `scripts/smoke-db.sh`, which impersonate
   real users through JWT claims and assert the rules.
8. **Compliance angle (Kenya Data Protection Act, 2019).** Personal data
   lives in `profiles` with self-scoped RLS; shop business data is
   isolated per shop. Because enforcement is per-row in Postgres,
   granting a partner (e.g. a bank viewing records for a loan) later
   becomes a scoped policy or a view — not a new code path that might
   leak.

Compared with Edge Functions for every operation, this model has less
code to maintain and no API/DB consistency drift; the trade-off is
logic in SQL and reliance on edge-layer throttling — acceptable for the
MVP's scale, and the function layer can be added later without touching
the rules above.

## Not in this surface (logged for later)

- Voiding a sale (status exists; stock-correction flow comes with it)
- Stock transfers between branches (multi-branch is out of MVP scope)
- Supplier/purchase-order intake documents
- Per-movement attachments (delivery notes) — Storage bucket work
