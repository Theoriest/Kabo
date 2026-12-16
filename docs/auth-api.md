# Kabo Auth API

Login and signup for Kabo, exposed as Supabase Edge Functions on top of
Supabase Auth. Roles (`owner` / `attendant`) live in `public.profiles` and
are embedded in every JWT as the `app_role` claim.

- **Active:** email + password signup (owner self-serve, attendant
  invite-only), login, attendant invites, password change.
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

**Anti-enumeration contract.** The response is uniform: it never
reveals whether the email/phone already had an account. A duplicate
attempt returns **byte-for-byte the same 201** as a fresh signup and
creates nothing (the unique constraint still rejects it — we simply
don't announce it). GoTrue's public `/auth/v1/signup` is disabled
(`enable_signup: false` in `supabase/config.jsonc`), so this function
is the only path that creates users; the oracle cannot be reached
around it.

**Client chaining (required).** On the 201, call `/login` with the
same credentials under a single spinner, then read `members` via
PostgREST for `shop_id` (RLS `members_select_same_shop` lets every
user see their own membership). A brand-new user flows straight into
the app; a returning user with the right password lands in their
existing account; a returning user with the wrong password gets the
normal `invalid_credentials` error.

### Owner signup (self-serve — no gate)

Strictly required: `email`, `password`, `full_name`. Everything else
is optional.

```json
{
  "email": "owner@duka.co.ke",
  "password": "duka2026",
  "full_name": "Wanjiku Kamau",
  "phone": "+254712345678",
  "shop_name": "Mama Njeri's Duka",
  "kra_pin": "P051234567X"
}
```

| Field | Required | Rules |
|---|---|---|
| `email` | yes | valid email address — the login identity |
| `password` | yes | 8–72 chars, must contain letters and digits |
| `full_name` | yes | 1–120 chars — profile, receipts, audit trail |
| `phone` | no | E.164 (e.g. `+254712345678`); future phone-OTP login and 2FA |
| `shop_name` | no | creates the shop + owner membership in the same flow |
| `kra_pin` | no | requires `shop_name` (400 otherwise) |

`role` is **no longer part of the contract**: owner is implicit.
(Legacy `role: "owner"` is still accepted; `role: "attendant"` without
an invite code returns `403 invite_required`.)

Response `201` — identical for new and existing accounts:

```json
{
  "ok": true,
  "data": {
    "message": "Signup received. If this account is new it is ready — sign in to continue.",
    "next_step": "login"
  }
}
```

No `user`, `shop` or `session` is ever returned — a session here would
be an existence oracle (we can only mint one on the new-account path).

Errors: `400` validation / weak password / `kra_pin` without
`shop_name` / conflicting `role`+`invite_code`; `403 invite_required`.
There is deliberately **no 409** — see [Security notes](#security-notes).

Side effects: creates the `auth.users` row and, via trigger, the
`public.profiles` row; with `shop_name`, also the `public.shops` row and
the owner `public.members` row. **If shop setup faults, the response
still returns the uniform 201** (a distinct error would reveal the
email was new) — the client discovers the missing shop after login and
recovers through the create-shop step. The returned JWT carries
`app_role`.

### Attendant signup (invite only)

Attendants cannot self-register. The body adds `invite_code`:

```json
{
  "email": "attendant@duka.co.ke",
  "password": "duka2026",
  "full_name": "Kiprotich",
  "invite_code": "KCJC26NZ"
}
```

- Codes are issued by owners via `POST /invite-attendant`.
- **Single-use, 7-day expiry, bound to the nominated email** — the
  redemption must present the same address, so a leaked code is useless
  without it.
- Success → the same uniform `201`; the `members` row
  (`role: attendant`, `invited_by: <owner>`) is attached server-side.
- Failure → `403 invite_invalid` with **one message covering all
  causes** (invalid / expired / already used / wrong email) so the
  response distinguishes nothing.
- `shop_name` / `kra_pin` are rejected on this path (`400`) — attendants
  do not create shops at signup.

## POST /invite-attendant — owner issues a code

Requires `Authorization: Bearer <owner access token>` (deploy with
normal JWT verification).

```json
{ "shop_id": "…", "email": "attendant@duka.co.ke" }
```

Response `201` — the plaintext code is shown **exactly once** (only its
SHA-256 hash is stored):

```json
{
  "ok": true,
  "data": {
    "invite_code": "KCJC26NZ",
    "email": "attendant@duka.co.ke",
    "shop_id": "…",
    "expires_at": "2026-12-23T10:00:00.000Z",
    "note": "Shown only now — share it with the attendant. Single use, this email only."
  }
}
```

Errors: `401` missing/invalid token, `403 forbidden` (not a member of
the shop, or not its owner), `400` validation.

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

## POST /change-password — rotate your password

Requires `Authorization: Bearer <access_token>`.

```json
{ "current_password": "duka2026", "new_password": "njeri2026!" }
```

Verifies the current password server-side, then updates through the
admin API. This is the **remediation hook for future breach checks**:
when a HaveIBeenPwned check flags a password, the client sends the
user straight here.

Response `200`:

```json
{ "ok": true, "data": { "password_updated": true, "user_id": "…" } }
```

Errors: `400 current_password_incorrect`, `400` weak/identical
password, `401` missing/invalid token.

Note: changing the password does **not** revoke other sessions — the
client should sign out other devices if that matters.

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

Invite/remove attendants is **live**: `POST /invite-attendant` issues
the codes; removal deletes the `members` row (RLS
`members_delete_owner` — an owner can delete any membership of their
shop, an attendant can remove themselves). Deleting that row is the
**RLS kill switch**: the account survives and can still sign in, but
every shop-scoped query returns empty.

Role changes are blocked at the database level except for privileged
services; shop-level rules are enforced by row-level security per shop.

## Security notes

- **User enumeration.** Login answers a deliberately vague
  `invalid_credentials`; signup returns a uniform `201` for new *and*
  existing accounts; GoTrue's public `/auth/v1/signup` is disabled so
  the oracle cannot be reached around the edge function. Accepted
  residuals: signup timing differs slightly between the create and
  duplicate paths, and a rare shop-setup fault only occurs on the
  new-account path — but neither changes the response body.
- **Signup policy.** Owners self-serve (open, by design — a pure
  invite gate would strangle adoption). Attendants only ever exist
  through owner-issued invite codes: single-use, 7-day expiry,
  email-bound, stored as SHA-256 hashes, claimed through an atomic
  `consume_attendant_invite()` update that cannot double-spend.
- **Defense layers.** (1) `enable_signup=false` forces every signup
  through our validation; (2) invite validation in the function;
  (3) RLS containment — an account with no `members` row sees zero
  shop data even if it slips through. The service-role key never
  leaves Edge Function secrets.
- **Rate limits.** `supabase/config.jsonc` sets
  `sign_in_signups = 30 / 5 min / IP` at the GoTrue layer. The
  edge-function path is **not** IP-throttled today — enable the
  scaffolded Turnstile/hCaptcha block in `config.jsonc` before launch
  (needs free keys). Phone-OTP signup later adds SMS-cost economics
  per attempt.
- **Passwords.** 8–72 chars, letters + digits; `POST /change-password`
  verifies the current password before rotating. A HaveIBeenPwned
  k-anonymity check is planned — when it flags a password, the client
  directs the user to `change-password`.
- **2FA.** Phone-OTP second factor is built and gated on the Twilio
  checklist above.

## Local testing

```bash
supabase start
supabase functions serve --no-verify-jwt   # local only
./scripts/smoke-auth.sh
./scripts/smoke-invites.sh
```

When deploying, `signup` and `login` must be deployed with
`--no-verify-jwt` (callers have no token yet); `invite-attendant` and
`change-password` run **with** normal JWT verification, as do `logout`
and `phone-2fa`.
