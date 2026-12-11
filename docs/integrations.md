# Kabo Integrations (M-Pesa, SMS, AI)

The three external integrations the MVP needs. Each one is **built and
ready and waiting**: the Edge Functions are fully implemented with real
provider calls, but refuse to run until the operator supplies
credentials and flips a feature flag — the same pattern as phone-OTP
2FA. `dry_run` modes make the flows testable with no credentials at all.

| Integration | Function(s) | Flag | Credentials |
|---|---|---|---|
| M-Pesa (Daraja STK) | `mpesa-stk`, `mpesa-callback` | `KABO_MPESA_ENABLED` | `DARAJA_CONSUMER_KEY/SECRET`, `DARAJA_SHORTCODE`, `DARAJA_PASSKEY` |
| SMS (Africa's Talking) | `sms-send`, `daily-summary` | `KABO_SMS_ENABLED` | `AFRICASTALKING_USERNAME`, `AFRICASTALKING_API_KEY` |
| AI assistant | `ai-assistant` | `KABO_AI_ENABLED` | `LLM_API_KEY` (+ optional `KABO_AI_MODEL`) |

## 1. M-Pesa STK Push

**Customer/POS flow.** Two supported orders of operations:

1. **Pre-payment** (the counter scenario): customer fills a basket →
   `mpesa-stk` pushes the STK prompt to their phone → customer approves
   → POS polls `mpesa-stk {action:"status"}` until `complete` → the sale
   is created with the M-Pesa receipt as reference.
2. **Pay for an existing document**: `mpesa-stk` with `sale_id` or
   `supply_order_id` (owner only) → the callback records the payment /
   completes the supply payment automatically.

```json
POST /functions/v1/mpesa-stk
{ "shop_id": "…", "phone": "+254712345678", "amount": 450,
  "client_uuid": "…", "sale_id": null, "supply_order_id": null }
```

**Callback security** (`mpesa-callback` is the only unauthenticated
endpoint — Safaricom calls it, not the app):

- every result is matched against a **pending `payment_requests` row**
  created when the STK push went out — nothing is trusted blindly;
- the callback **amount must match the requested amount**;
- receipts can be recorded **once** (idempotent replays change nothing);
- unknown or already-resolved requests are acknowledged with
  `matched: false` and no side effects — no error leaks to the provider.

`payment_requests` holds the full audit: pending → complete/failed with
Daraja's result codes and receipt numbers.

**Go-live note** (from the scope): production Daraja needs a registered
Paybill/Till and Safaricom approval. Until then the sandbox is used and
pilots can type M-Pesa references by hand — the `payments` rows are
identical either way.

## 2. SMS (Africa's Talking)

Two producers, one channel:

- `sms-send` — free-text messages and event messages
  (`event: "low_stock"` builds the low-stock list from `product_stock`;
  `event: "daily_summary"` composes the day's numbers).
- `daily-summary` — cron-ready end-of-day summaries for one or all
  shops. Call it with a user token, or let the scheduler call it with
  the `x-kabo-cron-secret` header (set `KABO_CRON_SECRET`).

**Cost control** (budget constraint from the scope): every sent message
is logged in `outbound_messages` — recipient, body, purpose, provider
reference and an estimated cost — append-only and visible to shop
members for review.

```json
POST /functions/v1/sms-send
{ "shop_id": "…", "event": "low_stock", "dry_run": true }
```

`dry_run: true` returns exactly what would be sent **without
credentials** — use it to develop and test freely.

## 3. AI assistant

```json
POST /functions/v1/ai-assistant
{ "question": "What is Turnover Tax?", "lang": "en" }
```

Response envelope (when active):

```json
{ "answer": "…", "sources": [{ "title": "…", "date": "…" }],
  "disclaimer": "This is general guidance, not professional legal or tax advice…" }
```

Contract (per the scope and risks section):

- answers must be grounded in the **dated** knowledge base (KRA, BRS,
  AGPO…) and **cite a source and date** for every claim;
- the disclaimer is always returned (English and Kiswahili variants);
- guidance only — never professional legal or tax advice.

The knowledge-base retrieval step is the remaining work here (marked
TODO in the function); the proxy, envelope and gating are done.

## Activation checklists

**M-Pesa (sandbox)**
1. Create a Daraja sandbox app; get consumer key/secret; note the
   test shortcode + passkey.
2. Export the four `DARAJA_*` values (see `.env.example`).
3. Expose `mpesa-callback` on a public URL and set
   `KABO_MPESA_CALLBACK_URL` (tunnel or deployed URL).
4. `KABO_MPESA_ENABLED=true` → run `./scripts/smoke-stubs.sh` (the gated
   cases flip from 503 to success).

**SMS**
1. Africa's Talking account + API key + sender ID.
2. Export `AFRICASTALKING_USERNAME` / `AFRICASTALKING_API_KEY`.
3. `KABO_SMS_ENABLED=true`; schedule `daily-summary` (dashboard cron or
   crontab, `x-kabo-cron-secret` header).

**AI**
1. `LLM_API_KEY` (+ `KABO_AI_MODEL` if not the default).
2. `KABO_AI_ENABLED=true`.
3. Fill the knowledge base before first use (answers must cite sources).

## Security notes

- `mpesa-callback` and `daily-summary` (cron mode) are the only
  endpoints without user JWTs. The callback validates against
  server-created rows; the cron requires `KABO_CRON_SECRET`.
- All other integration endpoints require a user token and check shop
  membership; paying a supplier is owner-only.
- Provider secrets live only in Edge Function secrets / `.env` —
  never in the database or the client.
- `outbound_messages` and `payment_requests` are append-only audit
  trails (RLS: shop members read, nobody edits).

## Verifying

```bash
supabase db reset
supabase functions serve --no-verify-jwt &
./scripts/smoke-stubs.sh   # 20 checks: gates, validation, dry runs,
                           # callback safety, permissions, audit log
```
