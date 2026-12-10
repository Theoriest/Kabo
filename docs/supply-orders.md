# Kabo Supply Orders

Shop-to-shop deliveries: a wholesaler (still just a Kabo shop — there is
no separate "supplier" entity) builds an invoice from their catalogue,
shows a QR code, and the receiving shop scans it, confirms the delivery
line by line, takes the stock in and pays.

```
supplier                          QR                        receiving shop
create_supply_order  ->  issue_supply_order  ->  resolve_supply_order (scan)
   (draft)               (stock out, invoice)      (claimed)
                                                        |
                                accept_supply_order ----+---> intake + goods-received note
                                reject_supply_order ----+---> everything returned
                                                        |
                        pay_supply_order (cash / M-Pesa reference, owner only)
                                                        |
                                                    completed
```

## Lifecycle

`draft → issued → claimed → accepted → completed`, with `rejected` as
the escape hatch. Statuses are enforced by the functions below.

## Stock & money semantics

| Moment | Supplier's books | Receiving shop's books |
|---|---|---|
| **issue** | stock deducted (`sale` ledger movements, linked to the order); **invoice document issued** | — |
| **accept** | sale recognised (revenue + P&L) for exactly the accepted lines; unaccepted goods return as compensating `adjustment` movements | intake at **invoice prices** (= their real cost), products matched/created by barcode; **goods-received note issued** |
| **reject** | everything returns as `adjustment` movements | nothing taken in |
| **pay** | payment recorded against their sale | payer-visible (`payments.payer_shop_id`) |

Notes:

- The supplier's stock leaves **at issue** (the goods physically travel),
  but revenue is recognised **at acceptance** — so a short delivery can
  never overstate sales, and the ledger stays append-only.
- The receiving shop's cost price is the invoice price: profit per item
  is answerable from the first sale onward.
- Lines the receiver's catalogue doesn't know are **auto-created by
  barcode** (cost = invoice price, initial selling price = cost — set
  your margin afterwards).

## Functions (PostgREST RPC)

| Function | Who | Purpose |
|---|---|---|
| `create_supply_order(shop_id, items[], reference?, note?)` | member | draft from the supplier's catalogue; returns `qr_token` |
| `issue_supply_order(order_id)` | member of supplier | checks/deducts stock, status `issued`, issues `supply_invoice` receipt |
| `resolve_supply_order(qr_token, shop_id)` | member of receiver | **the QR scan** — binds the shop (`claimed`) and returns the invoice lines |
| `accept_supply_order(order_id, accepted[]?)` | member of receiver | per-line intake + supplier sale + `supply_grn` receipt |
| `reject_supply_order(order_id, reason?)` | member of receiver | all goods return to the supplier |
| `pay_supply_order(order_id, amount, method, reference?)` | **owner** of receiver | manual payment now (STK push later writes the same rows); fully paid ⇒ `completed` |
| `delete_supply_order(order_id)` | **owner** of supplier | drafts only |

Items look like `[{"product_id": "…", "quantity": 10, "unit_price": 150}]`
(`unit_price` defaults to the product's selling price). Acceptance takes
`[{"item_id": "…", "quantity": 9}]`; omitted lines default to their full
invoiced quantity.

The `supply_order_balances` view gives `paid_amount` and `balance` per
order to both parties.

## Documents

Issuing produces a `supply_invoice` receipt on the supplier's side and
acceptance a `supply_grn` (goods-received note) on the receiver's —
both immutable snapshots printable through `receipt-render`
(see [receipts.md](receipts.md)).

## Security notes

- **The QR token is a capability, not authorisation**: whoever scans it
  must still be signed in and a member of the claiming shop. A leaked
  QR photo without an account gets nothing.
- Both shops see the order (RLS on `supply_orders`/`supply_order_items`);
  outsiders see neither.
- Payment is **owner-only** and cannot exceed the outstanding balance;
  payment rows are immutable except the M-Pesa reference (typed in by
  hand until Daraja go-live).
- Cross-shop data exposure is limited to the traded document: the
  receiver never sees the supplier's other sales, stock or prices —
  only the invoice lines.

## Not in this surface (logged for later)

- Expiry of unclaimed QR orders
- Delivery notes/attachments (Storage bucket work)
- Automatic STK push to pay the supplier (comes with Daraja)
- Returns *after* acceptance (customer returns are a separate flow)

## Verifying

```bash
supabase db reset
./scripts/smoke-supply.sh   # 30 checks: full lifecycle, ledger maths,
                            # permissions, isolation, rejection, payments
```
