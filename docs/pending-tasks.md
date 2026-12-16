# 📌 Kabo — Pending Tasks

*A plain-English list of everything still to do. Tick things off as they
land, add new ones as we think of them.*

*Last updated: 16 December 2026*

## 🟢 Where we stand

The back end is **done and tested** — 199 checks across 10 smoke suites,
all green, everything merged to `main`. The signup hardening (uniform
responses, invite-only attendants, password change) is in. What's left
splits into: wiring up Git and the online Supabase, a handful of small
code jobs, a few decisions to make before launch, and two big stages
(the app itself, and going live).

## ✅ Recently landed

- [x] Uniform anti-enumeration signup, invite-only attendants, change-password endpoint
- [x] All 15 branches merged into `main` — clean tree, 199/199 tests
- [x] Kiswahili receipt label fix (first pass) on its own branch
- [x] CI now resets + seeds the database **right before** the test suites, so the "dirty database" false alarms can't happen

## 1️⃣ Git — small stuff first

- [ ] **Connect this repo to the remote** — the remote exists on GitHub,
      but this local repo doesn't point at it yet:
      `git remote add origin <your-repo-url>`, then
      `git push -u origin main` and `git push origin --all`
- [ ] **Watch the first CI run** — the workflow has never actually
      executed; after the push, check the Actions tab and confirm all
      10 suites pass in the cloud
- [ ] *(Recommended)* Protect `main` on GitHub: require the CI check to
      pass before anything merges

## 2️⃣ Supabase (online) — set up for building

- [ ] `supabase login` + `supabase link --project-ref <ref>` — link the
      CLI to the online project
- [ ] `supabase db push` — sends every migration (schema, RLS,
      functions, storage buckets) in order
- [ ] **Turn OFF public sign-ups in the dashboard**
      (Authentication → Email → "Enable sign ups"). Our protection
      lives in `config.jsonc`, which only controls the *local* stack —
      the online project is wide open until this is flipped.
      *(This was vulnerability #3 in the GoTrue review.)*
- [ ] Decide on "Confirm email": keep it **off** while there is no
      email service; revisit with the password-recovery task below
- [ ] Set the Site URL — can wait until the PWA has a real address
- [ ] Glance at the dashboard rate limits — hosted defaults are not the
      same as our `config.jsonc` values
- [ ] Copy the API keys (URL + anon key) from Settings → API — the
      frontend will need them
- [ ] **Decision needed:** signup/login/invite/change-password are Edge
      Functions — they only exist on the online project once deployed.
      Either build the frontend against the local stack for now, or
      deploy *just the auth functions* (the minimum). Integration
      secrets, cron and the rest all wait.

> The smoke tests and CI keep using a **local** stack either way — the
> online project doesn't replace them.

## 3️⃣ Small code jobs waiting

- [ ] **Password recovery** — today there is *no way* to reset a
      forgotten password (no email service exists). Needs an SMTP
      decision first. Real launch blocker.
- [ ] **Email ownership policy** — right now nobody proves they own the
      email they sign up with (deliberate, because there's no SMTP).
      Decide before launch.
- [ ] **AI knowledge-base retrieval** — the one `TODO` left in code
      (`ai-assistant/index.ts`); answers must cite dated sources
      (KRA, BRS, AGPO…)
- [ ] **Staff role promotion** — the database already lets an owner
      change a member's role, but no doc or endpoint describes it.
      Write it into `api-endpoints.md` (or add an edge function)
- [ ] **Postman collection refresh** — add `invite-attendant` and
      `change-password`, and update Signup to the new "always 201, no
      session" shape
- [ ] **Stale numbers** — `deployment.md` still says "eight smoke
      suites, 138+ assertions" (it's 10 suites / 199 checks), and the
      README branch list is missing the two newest branches
- [ ] **More Kiswahili receipt wording** — you're mid-way through
      these; continue on `fix/receipt-kiswahili-labels`

## 4️⃣ Before launch (not now — decided later)

- [ ] Captcha keys (Turnstile) — the signup path has no bot barrier yet
- [ ] HaveIBeenPwned password check — the `change-password` endpoint is
      already waiting as the remedy
- [ ] Sign-ups off **on the real production project** too (same toggle
      as above)
- [ ] Privacy notice at signup (Kenya Data Protection Act, 2019)
- [ ] The full go-live list lives in `docs/deployment.md` §7

## 5️⃣ The two big stages

- [ ] **The PWA itself** (React + Vite + Tailwind) — not started; the
      whole backend contract is ready in `docs/api-endpoints.md`,
      Swagger and Postman
- [ ] **Going live** — hosted Supabase final config, deploy the
      functions, then activate integrations one at a time (M-Pesa
      sandbox → SMS → AI; each has a checklist in `docs/integrations.md`)

## 🪤 Known traps (don't get caught twice)

- `smoke-db` and `smoke-credit` only pass on a **freshly reset**
  database (they use fixed test data). Before a full local run:
  `supabase db reset`. CI now does this automatically right before the
  suites.
- `supabase/config.jsonc` only governs the **local** stack — anything
  auth-related must be set again in the online dashboard.
