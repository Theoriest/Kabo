# Kabo Permissions & Session Management

The definitive access-control contract for the Kabo backend: who may do
what, how sessions work, and which layer enforces each rule. The API
surface is in [`api-endpoints.md`](api-endpoints.md); this document is
the authority on **who** may call **what**.

## Roles

| Role | Scope (project brief) |
|---|---|
| **Owner** | full access to their shop |
| **Attendant** | sales and stock intake only |
| **Public** | sign-up, sign-in, M-Pesa callback only |
| **Service** | Edge Functions and migrations (server-side, never the client) |

Roles live in `profiles.role` (app-wide, set at signup) and
`members.role` (per shop). Both are embedded in the JWT as `app_role` —
but **the claim is a hint**: every function and policy re-derives
authority from `members` / `profiles` tables.

## Permission matrix (enforced)

| Operation | Owner | Attendant | Enforced by |
|---|:---:|:---:|---|
| POS sale (cash / M-Pesa / other) | ✓ | ✓ | `create_sale` member check |
| POS sale on credit | ✓ | ✓ | `create_sale` (credit = a sale; documented decision) |
| Stock intake | ✓ | ✓ | `record_stock_movement` member check |
| Stock adjustment (corrections) | ✓ | — | `record_stock_movement` owner check |
| Product add (new barcode) | ✓ | ✓ | RLS insert member |
| Product name / unit / reorder level | ✓ | ✓ | `guard_product_update` |
| Product prices / barcode / archive | ✓ | — | `guard_product_update` |
| Product hard delete | ✓ | — | `delete_product` |
| **Record / edit expenses** | ✓ | — | RLS owner policies |
| Delete expenses | ✓ | — | RLS owner policy |
| **P&L / financial reports** | ✓ | — | `pnl` owner check |
| Customers: list / add / edit | ✓ | ✓ | RLS member |
| Customer delete | ✓ | — | RLS owner (and only without history) |
| Record repayment | ✓ | ✓ | `record_repayment` member check |
| Customer statement / balances | ✓ | ✓ | `customer_statement` member check |
| Supply order create / issue | ✓ | ✓ | member check (issuing = selling) |
| QR scan / accept / reject delivery | ✓ | ✓ | member check (accepting = intake) |
| Pay supplier | ✓ | — | `pay_supply_order` owner check |
| Delete supply draft | ✓ | — | `delete_supply_order` owner check |
| Read / render receipts | ✓ | ✓ | RLS + `receipt-render` (caller's token) |
| Manage receipt templates | ✓ | — | RLS owner |
| M-Pesa STK for a sale | ✓ | ✓ | `mpesa-stk` member check |
| M-Pesa STK to pay a supplier | ✓ | — | `mpesa-stk` owner check |
| SMS event messages (low stock, summary) | ✓ | ✓ | `sms-send` member check |
| **SMS custom messages** (cost per send) | ✓ | — | `sms-send` owner check |
| Manual daily summary | ✓ | ✓ | `daily-summary` (own shops only!) |
| AI assistant | ✓ | ✓ | `ai-assistant` member check |
| Invite / remove members, set roles | ✓ | — | RLS `members` owner |
| Leave a shop | ✓ | ✓ (self) | RLS `members` |
| Shop settings | ✓ | — | RLS `shops` owner |
| Create a new shop | ✓ | ✓ | `create_shop` (any account) |
| Manage own 2FA / profile | ✓ | ✓ (self) | `phone-2fa`, RLS `profiles` |
| Edit stock ledger / receipts / payments history | — nobody — | | append-only triggers |
| Change own role | — nobody — | | `guard_profile_role` |

Bold rows were **tightened** in the `feat/api-permissions` work: the
scope gives attendants "sales and stock intake only", so expenses,
financial reports and paid SMS are owner territory.

**Note — RLS semantics:** denied INSERTs raise an error; denied
UPDATE/DELETE silently affect zero rows (Postgres behavior). Clients
must check affected-row counts; the API layer should translate.

## Auth posture per endpoint

| Endpoint class | Auth | Deploy flag |
|---|---|---|
| `signup`, `login` | none (public by design) | `--no-verify-jwt` |
| `mpesa-callback` | none — validated against pending `payment_requests` rows, amount-checked, idempotent | `--no-verify-jwt` |
| `daily-summary` | `x-kabo-cron-secret` **or** user JWT (scoped to own shops) | `--no-verify-jwt` |
| `logout`, `phone-2fa`, `receipt-render`, `mpesa-stk`, `sms-send`, `ai-assistant` | user JWT + membership checks in code | default (edge JWT verify) |
| PostgREST tables / RPCs | user JWT; RLS + function checks | — |

Every non-public function validates the bearer token with
`auth.getUser` before touching data; table access additionally goes
through RLS. Two boundaries, no gaps.

## Session management

| Setting | Value | Why |
|---|---|---|
| Access token (JWT) lifetime | **1 hour** (`jwt_expiry`) | short-lived bearer tokens |
| Refresh tokens | **rotating**, reuse window 10s | stolen refresh tokens die on reuse detection |
| Session timebox | **24h** forced re-login | tills are shared between owner and attendants |
| Idle timeout | **12h** inactivity logout | a forgotten till logs itself out overnight |
| Logout | **server-side revocation** (`logout` function) | the refresh token is revoked, not just dropped client-side |
| Password changes | recent re-auth + current password required | account-takeover hygiene |

Lifecycle:

```
login (email+password | phone OTP) -> JWT (1h) + refresh token
   -> app silently refreshes (rotation) for up to 24h
   -> forced re-login at timebox / 12h idle / server logout
```

PWA guidance: supabase-js persists the session locally — acceptable on
the shop's own phone thanks to the timebox; add biometric re-auth in
the app later if tills are shared more widely.

Claims in the JWT: `sub` (user id), `app_role`, `aal` (assurance level,
rises with 2FA), `exp`. Treat `app_role` as a UI hint only —
authorisation always re-checks `members`.

## Defense in depth (how it all fits)

1. **Edge**: CORS, payload validation, token verification, per-function
   role checks.
2. **Database**: RLS scoping (shop isolation), SECURITY DEFINER RPCs
   with their own membership checks, grants revoked from `anon`.
3. **Triggers**: append-only ledgers (stock, receipts, repayments,
   messages), immutable sale/payment fields, role-change guard.
4. **Audit**: every document is an immutable snapshot; every SMS and
   STK request is logged; nothing sensitive is deletable.

## Verifying

```bash
supabase db reset
supabase functions serve --no-verify-jwt &
./scripts/smoke-permissions.sh   # 12 checks: the contested matrix rows,
                                 # positive controls, SMS cost rule,
                                 # and the daily-summary scoping leak
```
