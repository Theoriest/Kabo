# Kabo Receipts & Templates

Every document Kabo produces is stored as a **receipt**: the sales
receipt handed to a customer, the supplier's invoice and the
goods-received note (from the supply-order flow), and credit repayment
slips. This is the layer that makes "store all these receipts" and
"print them again later" work.

## Design: data vs presentation

| Piece | Where | Changes? |
|---|---|---|
| Document data | `receipts.snapshot` (JSON) | **Never** — captured at issue time |
| Layout | `receipt_templates.config` | Editable by the shop owner |
| Rendering | `receipt-render` Edge Function | Code |

The snapshot holds the document *as it was*: item names and prices at
sale time, cashier, totals, payment references. Reprinting a receipt
next year produces the identical document even after prices change —
which is also what keeps the books defensible (Kenya Data Protection
Act and tax record-keeping both reward immutability).

Receipts are **immutable**: editing or deleting one raises
`receipts are immutable; issue a new document instead`. Corrections are
new documents, exactly like the stock ledger.

## Tables

### `receipt_templates`
Per shop, presentation only.

| Column | Notes |
|---|---|
| `name` | e.g. "Classic 80mm", "Swahili kiosk slip" |
| `config` | JSON layout (see below) |
| `paper_width_mm` | `58` or `80` (standard thermal rolls) |
| `language` | `en` or `sw` — label set (Risiti/Jumla/…) |
| `is_default` | exactly one default per shop (unique index) |

Managed by **owners only**; members can read.

### `receipts`

| Column | Notes |
|---|---|
| `receipt_type` | `sale`, `supply_invoice`, `supply_grn`, `repayment` |
| `receipt_number` | sequential **per shop + type** (advisory-locked) |
| `template_id` | the template used at issue time (nullable) |
| `sale_id` | link to the sale (`supply_order_id` / `customer_id` arrive with their tables) |
| `snapshot` | the rendered data — immutable |

Members can read their shop's receipts; writes happen only through
`issue_receipt()`.

## Template config

```json
{
  "header": {
    "shop_name": true,
    "phone": true,
    "kra_pin": true,
    "logo_url": "https://…/logo.png",
    "extra_lines": ["Biashara ya Mama Njeri"]
  },
  "title": "RISITI YA MAUZO",
  "footer_lines": ["Asante sana!", "Karibu tena"],
  "show": { "cashier": true, "customer": true, "mpesa_reference": true },
  "labels": { "total": "JUMLA" }
}
```

Everything is optional — missing fields fall back to sensible defaults
in the renderer (`supabase/functions/_shared/receipt.ts`).

## Issuing documents

`issue_receipt(p_shop_id, p_receipt_type, p_source_id, p_template_id?)`
builds the snapshot from the live records and stores the document. It
is called automatically:

- **inside `create_sale()`** — every sale issues its receipt in the
  same transaction (the response carries `receipt_id` and
  `document_number`),
- by the supply-order flow for invoices and goods-received notes,
- by the credit flow for repayment slips (next steps).

## Rendering & printing

`POST /functions/v1/receipt-render` with
`{ "receipt_id": "…", "format": "html" | "escpos" | "pdf" }` and the
user's access token (RLS: shop members only).

| Format | Output | Use |
|---|---|---|
| `html` | print-ready page sized to 58mm/80mm | browser print, print-to-PDF, previews |
| `escpos` | base64 ESC/POS byte stream | thermal receipt printers (Bluetooth/USB from the PWA) |
| `pdf` | `501 pdf_not_enabled` for now | print the HTML to PDF meanwhile |

Printing is a PWA concern: the phone talks to the printer (Web
Bluetooth / USB serial for ESC/POS, or the browser print dialog); the
backend only renders bytes.

## Security notes

- Receipts carry business data (items sold, prices) — RLS limits reads
  to shop members, and the render function runs with the *caller's*
  token so the same boundary applies.
- Templates are owner-managed (presentation only — tampering with a
  template cannot change stored document data).
- Snapshots never contain card/bank data: only what the document
  prints (names, totals, M-Pesa references the shop typed in).

## Verifying

```bash
supabase db reset        # migrations + seed
supabase functions serve --no-verify-jwt
./scripts/smoke-receipts.sh   # 14 checks: issue, snapshot, numbering,
                              # immutability, templates, isolation, render
```
