# Kabo Credit (the duka book)

"Loan" in the shop owner's words means **shop credit**: the customer
takes goods today and pays later, in one go or in instalments (cash or
M-Pesa reference). Kabo tracks the book, not the lending — no interest,
no external lender (that is a later partnership).

## Model

- `customers` — per shop (name, phone), the minimum personal data the
  flow needs (Kenya Data Protection Act, 2019).
- A **credit sale is a normal sale** — items, stock deduction, receipt —
  with **no payment row**. The balance is *derived*: sale totals minus
  repayments. Nothing to drift out of sync.
- `credit_repayments` — an append-only ledger of money coming back.
  Corrections are new rows (same rule as stock movements).
- Customers with sale or repayment history can never be deleted —
  the book keeps its pages (`on delete restrict`).

## Functions (PostgREST RPC)

| Function | Who | Purpose |
|---|---|---|
| `create_sale(..., p_customer_id)` | member | `payment_method: "credit"` writes the sale **without** a payment row and needs a customer |
| `record_repayment(shop_id, customer_id, amount, method, sale_id?, reference?)` | member | collects money; optionally allocated to one sale; issues a repayment-slip receipt |
| `customer_statement(customer_id, from?, to?)` | member | credit total, repaid total, balance, per-sale balances and the repayment list |
| `customer_balance(customer_id)` | member | what the customer owes right now |
| `customer_balances` (view) | member | all customers with their balances |

Repayments are capped: never more than the target sale's balance (when
allocated) or the customer's overall balance (when unallocated), and a
settled customer cannot be overpaid.

## POS integration

The counter flow is one `create_sale` call:

```json
{
  "p_shop_id": "…",
  "p_items": [{ "product_id": "…", "quantity": 2 }],
  "p_payment_method": "credit",
  "p_customer_id": "…"
}
```

`payment_status` in the response is `"credit"` (vs `"paid"`). Cash and
M-Pesa sales behave exactly as before; only `credit` defers the money.

## Documents

- The sale receipt carries the customer's name and phone (for them to
  keep).
- Every repayment issues an immutable **repayment slip**
  (`receipt_type: repayment`), printable via `receipt-render`
  ([receipts.md](receipts.md)) — the customer's proof of payment.

## Security & privacy notes

- Customer rows are scoped to their shop by RLS; outsiders see nothing.
- Personal data kept: name + phone. No ID numbers, no addresses — add
  fields only with a stated purpose.
- Repayments are append-only and receipted, so a shop attendant cannot
  quietly erase a customer's payment history.
- Statements only answer about customers of shops the caller belongs to.

## Not in this surface (logged for later)

- Interest, repayment schedules or credit limits (lending is out of MVP)
- SMS reminders to customers (comes with the SMS integration)
- Splitting one repayment across several sales automatically
  (unallocated repayments already cover the balance)

## Verifying

```bash
supabase db reset
./scripts/smoke-credit.sh   # 26 checks: credit sales, allocation,
                            # caps, statements, immutability, isolation
```
