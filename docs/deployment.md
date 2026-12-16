# Kabo Deployment Guide

Everything in this repository runs on a local Supabase stack today;
this guide is the path to hosted production. Two external resources
are needed when you get there: **a hosted Supabase project** and **a
GitHub repository**.

## 1. Environments

| Environment | Supabase | Purpose |
|---|---|---|
| local | `supabase start` (this machine, podman) | development + smoke suites |
| hosted (staging/prod) | Supabase project | pilot with the 5–10 Nairobi shops |

## 2. Backend: Supabase

```bash
supabase login
supabase link --project-ref <your-project-ref>
supabase db push                # applies every migration, in order
supabase db dump --data-only    # NEVER push the local seed to prod
```

- The migrations in `supabase/migrations/` are the complete schema —
  the hosted project is built from them, not from manual clicks.
- **Do not run `seed.sql` in production** — it creates demo users
  (`owner@demo.kabo.test`) and demo stock.

### Auth configuration (hosted dashboard / config)

- Set `site_url` and `additional_redirect_urls` to the real PWA URL
  (mirror of `supabase/config.jsonc`).
- Keep email confirmations **off** only for the sandbox pilot.
- Phone OTP login/2FA: enable `auth.sms` + `auth.mfa.phone` once Twilio
  credentials exist (checklist in `docs/auth-api.md`).

### Edge Functions — deploy matrix

Deploy flags matter: functions without user JWTs do their own auth.

| Function | Flag | Own auth |
|---|---|---|
| `signup`, `login` | `--no-verify-jwt` | none (public sign-in) |
| `mpesa-callback` | `--no-verify-jwt` | validated against `payment_requests` |
| `daily-summary` | `--no-verify-jwt` | `x-kabo-cron-secret` **or** user JWT |
| `logout`, `phone-2fa`, `receipt-render`, `mpesa-stk`, `sms-send`, `ai-assistant` | default (JWT verified) | user JWT + membership checks |
| `invite-attendant`, `change-password` | default (JWT verified) | user JWT + owner membership / current-password checks |

```bash
supabase functions deploy signup --no-verify-jwt
supabase functions deploy login --no-verify-jwt
supabase functions deploy mpesa-callback --no-verify-jwt
supabase functions deploy daily-summary --no-verify-jwt
supabase functions deploy logout phone-2fa receipt-render mpesa-stk sms-send ai-assistant
supabase functions deploy invite-attendant change-password
```

Then set secrets (never in git):

```bash
supabase secrets set KABO_CRON_SECRET=... \
  DARAJA_CONSUMER_KEY=... DARAJA_CONSUMER_SECRET=... \
  DARAJA_SHORTCODE=... DARAJA_PASSKEY=... \
  KABO_MPESA_CALLBACK_URL=https://<project>.functions.supabase.co/mpesa-callback \
  AFRICASTALKING_USERNAME=... AFRICASTALKING_API_KEY=... \
  LLM_API_KEY=... \
  KABO_MPESA_ENABLED=true KABO_SMS_ENABLED=true KABO_AI_ENABLED=true
```

### Scheduled jobs

- `daily-summary` at **18:30 EAT** daily (Dashboard → Edge Functions →
  Schedules, or `pg_cron` calling the function via `net.http_post`).
- Send the `x-kabo-cron-secret` header in the schedule configuration.

## 3. Storage

Buckets and policies come with migration
`20261211000000_storage_buckets.sql`:

- `kabo-receipts/<shop_id>/<file>` — archived receipt PDFs (private)
- `kabo-logos/<shop_id>/<file>` — shop logos for printed receipts (public)

No manual bucket setup needed after `db push`.

## 4. Front-end (PWA)

- Host on **Vercel or Netlify** (scope), build `npm run build` output.
- Set `VITE_SUPABASE_URL` / `VITE_SUPABASE_ANON_KEY` (anon key is public
  by design — RLS is the boundary).
- Add the final URL to Supabase Auth redirect URLs.

## 5. CI

`.github/workflows/ci.yml` runs the full verification on every push and
PR: starts a local Supabase stack in the runner, applies migrations,
serves the Edge Functions and runs all eight smoke suites (138+
assertions). Push the repository to GitHub and it runs as-is.

## 6. Cost & rate budgets

| Item | Budget | Control |
|---|---|---|
| SMS | ~KES 1 per message | `outbound_messages` log with estimated cost — review monthly; `daily-summary` is 1 SMS/shop/day |
| AI | per-request tokens | usage limits per shop when the assistant goes live; answers capped at 1024 tokens |
| PostgREST | — | `max_rows: 1000` already set in `config.jsonc` |
| Auth | — | rate limits already set in `config.jsonc` (sign-ups, OTP, token refresh) |
| M-Pesa | per transaction | sandbox free; live charges per STK push |

## 7. Go-live checklist

- [ ] Hosted project created; `db push` clean
- [ ] Seed data NOT applied; demo accounts do not exist
- [ ] Auth site/redirect URLs point at the real PWA
- [ ] Secrets set; feature flags flipped one integration at a time
- [ ] `mpesa-callback` reachable publicly and matching `KABO_MPESA_CALLBACK_URL`
- [ ] Daily summary scheduled; first run checked in `outbound_messages`
- [ ] All smoke suites green in CI on the release commit
- [ ] Data Protection basics: privacy notice shown at signup, data
      export path documented (Kenya Data Protection Act, 2019)
