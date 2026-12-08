# Kabo Auth API

Login and signup for Kabo, exposed as Supabase Edge Functions on top of
Supabase Auth. Roles (`owner` / `attendant`) live in `public.profiles` and
are embedded in every JWT as the `app_role` claim.

- **Active:** email + password signup and login.
- **Ready and waiting:** phone OTP login and phone-OTP 2FA — fully
  implemented, gated until an SMS provider is configured (checklist below).

Base URL (local stack): `http://127.0.0.1:54321/functions/v1`
All request/response bodies are JSON.

## Conventions

Every response is an envelope:

```json
{ "ok": true,  "data": { ... } }
{ "ok": false, "error": { "code": "invalid_credentials", "message": "..." } }
```

Requests that act on behalf of a signed-in user require the header
`Authorization: Bearer <access_token>`.

## POST /signup — create an account

Request:

```json
{
  "email": "owner@duka.co.ke",
  "password": "duka2026",
  "full_name": "Wanjiku Kamau",
  "phone": "+254712345678",
  "role": "owner",
  "shop_name": "Mama Njeri's Duka",
  "kra_pin": "P051234567X"
}
```

| Field | Required | Rules |
|---|---|---|
| `email` | yes | valid email address |
| `password` | yes | 8–72 chars, must contain letters and digits |
| `full_name` | yes | 1–120 chars |
| `phone` | no | E.164 (e.g. `+254712345678`); kept for future phone-OTP 2FA |
| `role` | no | `owner` (default — the shop owner signs up first) or `attendant` |
| `shop_name` | no | creates the shop in the same flow and makes the user its owner |
| `kra_pin` | no | the shop's KRA PIN, stored for receipts and tax guidance |

Response `201`:

```json
{
  "ok": true,
  "data": {
    "user": { "id": "…", "email": "owner@duka.co.ke", "role": "owner", "full_name": "…", "phone": "+254712345678" },
    "shop": { "shop_id": "…", "name": "Mama Njeri's Duka", "role": "owner" },
    "session": { "access_token": "…", "refresh_token": "…", "token_type": "bearer", "expires_in": 3600, "expires_at": 1796709443 }
  }
}
```

Errors: `400` validation / weak password, `409 email_taken`,
`400 shop_setup_failed` (account is created but shop setup failed —
retry with `create_shop` via the database API).

Side effects: creates the `auth.users` row and, via trigger, the
`public.profiles` row; with `shop_name`, also the `public.shops` row and
the owner `public.members` row. The returned JWT carries `app_role`.

## POST /login — sign in

**Email + password** (active):

```json
{ "email": "owner@duka.co.ke", "password": "duka2026" }
```

**Phone + OTP** (ready and waiting — see activation checklist):

```json
{ "phone": "+254712345678" }                  // step 1: request an OTP
{ "phone": "+254712345678", "code": "123456" } // step 2: verify and sign in
```

Response `200`:

```json
{
  "ok": true,
  "data": {
    "user": { "id": "…", "email": "…", "role": "owner" },
    "profile": { "id": "…", "role": "owner", "full_name": "…", "phone": "…" },
    "session": { "access_token": "…", "refresh_token": "…", "token_type": "bearer", "expires_in": 3600, "expires_at": 1796709443 }
  }
}
```

Errors: `400 bad_request` (missing fields), `401 invalid_credentials`
(deliberately vague — never reveals whether an email exists),
`503 phone_auth_disabled` while the SMS channel is off.

## POST /logout — end the session

Requires `Authorization: Bearer <access_token>`.

Response `200`: `{ "ok": true, "data": { "signed_out": true, "user_id": "…" } }`
Errors: `401 unauthorized` for a missing or invalid token.

## POST /phone-2fa — phone OTP second factor

Requires `Authorization: Bearer <access_token>`.
Body is `{ "action": "...", ...params }`:

| Action | Params | Behaviour |
|---|---|---|
| `status` | — | **Live now.** Lists enrolled factors and the current assurance level, and reports whether phone 2FA is active |
| `enroll` | `phone` | Enrols the phone factor and sends an OTP (gated) |
| `challenge` | `factor_id` | Re-sends an OTP (gated) |
| `verify` | `factor_id`, `code`, `challenge_id`? | Verifies the OTP and returns a session at the higher assurance level (gated) |
| `unenroll` | `factor_id` | Removes the factor (gated) |

`status` response:

```json
{
  "ok": true,
  "data": {
    "user_id": "…",
    "assurance_level": "aal1",
    "factors": [],
    "phone_2fa_ready": true,
    "phone_2fa_active": false,
    "note": "Implementation is ready and waiting. Activate with Twilio credentials + KABO_PHONE_AUTH_ENABLED=true."
  }
}
```

Gated actions return `503 phone_auth_disabled` until activation.

## Activation checklist — phone OTP login & 2FA

1. Create a Twilio account and a **Messaging Service SID**.
2. Export the credentials (never commit them — see `.env.example`):
   ```bash
   export SUPABASE_AUTH_SMS_TWILIO_ACCOUNT_SID=ACxxx
   export SUPABASE_AUTH_SMS_TWILIO_MESSAGE_SERVICE_SID=MGxxx
   export SUPABASE_AUTH_SMS_TWILIO_AUTH_TOKEN=xxx
   ```
3. In `supabase/config.jsonc` set:
   - `auth.sms.enabled = true` and `auth.sms.twilio.enabled = true`
   - `auth.mfa.phone.enroll_enabled = true` and `auth.mfa.phone.verify_enabled = true`
4. Restart the stack (`supabase stop && supabase start`).
5. Start the functions with `KABO_PHONE_AUTH_ENABLED=true`.
6. Verify with `./scripts/smoke-auth.sh` — the gated cases flip from `503`
   to success statuses automatically.

For local testing without a provider, set `auth.sms.test_otp` in
`supabase/config.jsonc` instead of step 1–2.

## Roles and permissions

| Capability | Owner | Attendant |
|---|---|---|
| Sell (POS), record stock intake | ✓ | ✓ |
| Expenses, P&L reports, settings | ✓ | — |
| Invite/remove attendants, shop setup | ✓ | — |

Role changes are blocked at the database level except for privileged
services; the shop-level rules land with the database schema work
(`feat/db-schema`), backed by row-level security per shop.

## Local testing

```bash
supabase start
supabase functions serve --no-verify-jwt   # local only
./scripts/smoke-auth.sh
```

When deploying, `signup` and `login` must be deployed with
`--no-verify-jwt` (callers have no token yet); `logout` and `phone-2fa`
can run with normal JWT verification.
