# Kabo — The Household Book for Small Business

Kabo is a mobile web app (PWA) that turns a phone into a point-of-sale and
stock book for Kenyan micro-retailers (dukas, kiosks, mini-marts, market
traders). Owners scan barcodes to add stock, sell through a simple checkout
(cash or M-Pesa), and get a live profit-and-loss view, low-stock alerts and
plain-language business guidance.

See [`docs/`](docs/) for the product brief and project scope.

## Tech stack

| Layer | Choice |
|---|---|
| Front-end | React + TypeScript + Vite + Tailwind CSS (PWA via Workbox) |
| Back-end | **Supabase** — Postgres, Auth, Edge Functions, scheduled jobs |
| Integrations | Safaricom Daraja (M-Pesa), Africa's Talking SMS, LLM API |
| Hosting | Vercel or Netlify |

## Repository layout

```
docs/                  Product brief and project scope
supabase/
  config.jsonc         Local Supabase stack + Auth configuration
  migrations/          Versioned SQL migrations (schema, RLS, functions)
  functions/           Edge Functions (auth API, M-Pesa, SMS, AI proxy)
  seed.sql             Demo data for local development
scripts/               Helper scripts (smoke tests, utilities)
```

## Prerequisites

- **Docker-compatible runtime** — this machine uses **Podman** with the
  Docker-compatible socket enabled (`systemctl --user enable --now podman.socket`).
  `DOCKER_HOST` must point at it:
  `unix://$XDG_RUNTIME_DIR/podman/podman.sock`
- **Supabase CLI** (v3.x) — installed at `~/.local/bin/supabase` on this
  machine. Install elsewhere with:
  ```bash
  curl -sL https://github.com/supabase/cli/releases/latest/download/supabase_linux_amd64.tar.gz \
    | tar -xz -C ~/.local/bin supabase
  ```
- **Node.js 24+** (for the front-end and scripts), **psql** (optional, for
  poking at the database directly).

## Local development

```bash
# 1. Start the full Supabase stack (Postgres, Auth, Edge Functions, Studio…)
supabase start

# 2. Apply migrations and seed data (also happens automatically on reset)
supabase db reset

# 3. Open Supabase Studio
#    http://127.0.0.1:54323
```

### Local service URLs (classic stack)

| Service | URL |
|---|---|
| API (Kong / PostgREST + Auth + Functions) | http://127.0.0.1:54321 |
| Postgres | `postgresql://postgres:postgres@127.0.0.1:54322/postgres` |
| Supabase Studio | http://127.0.0.1:54323 |
| Inbucket (local email testing) | http://127.0.0.1:54324 |
| Edge Function inspector | chrome://inspect (port 8083) |

`supabase status` prints the live URLs and the anon/service-role keys.

## Authentication

Sign-up and login are exposed as Edge Functions (see
[`docs/auth-api.md`](docs/auth-api.md)) backed by Supabase Auth:

- **Email + password** — the active sign-in method (8+ chars, letters + digits).
- **Phone OTP login and phone-OTP 2FA** — fully wired and **ready and waiting**:
  the code and configuration are in place but the SMS channel is disabled
  until Twilio credentials are supplied. To activate:
  1. Create a Twilio Account SID + Messaging Service SID.
  2. Export `SUPABASE_AUTH_SMS_TWILIO_ACCOUNT_SID`,
     `SUPABASE_AUTH_SMS_TWILIO_MESSAGE_SERVICE_SID`,
     `SUPABASE_AUTH_SMS_TWILIO_AUTH_TOKEN` (see `.env.example`).
  3. Set `auth.sms.enabled = true` and `auth.sms.twilio.enabled = true` in
     `supabase/config.jsonc`, and flip `auth.mfa.phone.enroll_enabled` /
     `verify_enabled` for 2FA.
  - For local testing without a provider, uncomment `auth.sms.test_otp` in
    `supabase/config.jsonc` instead.

Roles: every user is an **owner** or an **attendant** (see the
[database schema docs](docs/database.md)). Owners get full access;
attendants get sales and stock intake only. Row-level security keeps each
shop's data visible only to its members.

The CRUD operations on stock (the movement ledger and product catalogue)
are defined in [`docs/stock-crud.md`](docs/stock-crud.md), including the
security model for exposing them directly through PostgREST. Issued
documents (receipts, invoices) are covered by
[`docs/receipts.md`](docs/receipts.md), and the shop-to-shop delivery
flow (QR invoice → accept → pay) by
[`docs/supply-orders.md`](docs/supply-orders.md), and shop credit
(the duka book) by [`docs/credit.md`](docs/credit.md). The external
integrations (M-Pesa, SMS, AI — all ready and waiting for credentials)
are documented in [`docs/integrations.md`](docs/integrations.md), and
the path to hosted production in
[`docs/deployment.md`](docs/deployment.md).

## Git workflow

Work happens on short-lived branches that merge back to `main` with
conventional commits (`feat:`, `fix:`, `docs:`):

```
feat/supabase-setup   → main   Supabase project + local stack
feat/auth-api         → main   login/signup API + phone-OTP 2FA ready
feat/db-schema        → main   Postgres schema, RLS, atomic sale functions
feat/stock-crud       → main   stock CRUD contract + DB support
feat/receipts         → main   immutable receipts + templates + rendering
feat/supply-orders    → main   QR invoice → accept → pay (shop-to-shop)
feat/credit           → main   customers, credit sales, repayments
feat/integration-stubs → main  M-Pesa, SMS, AI (ready and waiting)
feat/platform         → main   storage buckets, CI, deployment guide
feat/api-endpoints    → main   the complete API endpoint contract
feat/api-permissions  → main   permission matrix, session management
feat/api-docs         → main   Swagger spec, Postman collection, docs site
```

The full backend contract for the PWA is in
[`docs/api-endpoints.md`](docs/api-endpoints.md), with the access-control
matrix and session model in
[`docs/permissions.md`](docs/permissions.md).

## API reference & docs site

```bash
./scripts/serve-docs.sh        # renders docs/*.md -> docs/*.html and
                               # serves the docs/ folder on :8088
```

Then open **http://127.0.0.1:8088/index.html** — every page links to the
others (and to the markdown sources). From there:

- **Swagger UI** — http://127.0.0.1:8088/swagger.html (interactive
  OpenAPI 3.1 reference; spec in `docs/openapi.yaml`)
- **Postman collection** — `docs/kabo.postman_collection.json`: import,
  set `anon_key`, run *Login* — the token is captured automatically.
