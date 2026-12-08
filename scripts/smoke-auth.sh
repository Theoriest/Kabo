#!/usr/bin/env bash
# Kabo auth API smoke test.
#
# Exercises signup, login, logout and the phone-OTP 2FA endpoints against
# a running local Supabase stack (`supabase start` + `supabase functions serve`).
#
# Usage:  ./scripts/smoke-auth.sh
# Env:    SUPABASE_URL (default http://127.0.0.1:54321)
#         SUPABASE_ANON_KEY (default: read from `supabase status`)
set -u

SUPABASE_URL="${SUPABASE_URL:-http://127.0.0.1:54321}"
PASS=0
FAIL=0

if [ -z "${SUPABASE_ANON_KEY:-}" ]; then
  SUPABASE_ANON_KEY="$(supabase status -o env 2>/dev/null | grep '^ANON_KEY=' | cut -d= -f2- | tr -d '"')"
fi
if [ -z "${SUPABASE_ANON_KEY:-}" ]; then
  echo "Could not determine SUPABASE_ANON_KEY — is the stack running? (supabase start)"
  exit 1
fi

FN="$SUPABASE_URL/functions/v1"
STAMP="$(date +%s)"
EMAIL="smoke-$STAMP@kabo.test"
PASSWORD="smoke1234"

check() { # check <name> <expected_status> <actual_status> [body]
  local name="$1" want="$2" got="$3" body="${4:-}"
  if [ "$want" = "$got" ]; then
    PASS=$((PASS + 1))
    echo "PASS  $name ($got)"
  else
    FAIL=$((FAIL + 1))
    echo "FAIL  $name — expected $want got $got"
    echo "      body: $(echo "$body" | head -c 300)"
  fi
}

post() { # post <function> <json> [token] -> "status\nbody"
  local fn="$1" body="$2" token="${3:-}"
  local auth=()
  [ -n "$token" ] && auth=(-H "Authorization: Bearer $token")
  curl -s -w '\n%{http_code}' -X POST "$FN/$fn" \
    -H "apikey: $SUPABASE_ANON_KEY" -H "Content-Type: application/json" \
    "${auth[@]}" -d "$body"
}

echo "== Kabo auth API smoke test against $FN =="

# 1. signup — happy path (with shop setup)
RESP="$(post signup "{\"email\":\"$EMAIL\",\"password\":\"$PASSWORD\",\"full_name\":\"Smoke Test\",\"role\":\"owner\",\"shop_name\":\"Smoke Duka\"}")"
STATUS="$(echo "$RESP" | tail -1)"
BODY="$(echo "$RESP" | sed '$d')"
check "signup creates account + session" 201 "$STATUS" "$BODY"
TOKEN="$(echo "$BODY" | python3 -c 'import sys,json; print(json.load(sys.stdin)["data"]["session"]["access_token"])' 2>/dev/null || true)"
SHOP_ID="$(echo "$BODY" | python3 -c 'import sys,json; print(json.load(sys.stdin)["data"]["shop"]["shop_id"])' 2>/dev/null || true)"
check "signup sets up the shop" "uuid" "$(echo "$SHOP_ID" | python3 -c 'import sys,uuid; uuid.UUID(sys.stdin.read().strip()); print("uuid")' 2>/dev/null || echo missing)"

# 2. signup — duplicate email
RESP="$(post signup "{\"email\":\"$EMAIL\",\"password\":\"$PASSWORD\",\"full_name\":\"Dup\"}")"
STATUS="$(echo "$RESP" | tail -1)"
BODY="$(echo "$RESP" | sed '$d')"
check "duplicate signup rejected" 409 "$STATUS" "$BODY"

# 3. signup — weak password
RESP="$(post signup "{\"email\":\"weak-$STAMP@kabo.test\",\"password\":\"short\",\"full_name\":\"Weak\"}")"
STATUS="$(echo "$RESP" | tail -1)"
BODY="$(echo "$RESP" | sed '$d')"
check "weak password rejected" 400 "$STATUS" "$BODY"

# 4. login — wrong password
RESP="$(post login "{\"email\":\"$EMAIL\",\"password\":\"wrongpass99\"}")"
STATUS="$(echo "$RESP" | tail -1)"
BODY="$(echo "$RESP" | sed '$d')"
check "wrong password rejected" 401 "$STATUS" "$BODY"

# 5. login — happy path
RESP="$(post login "{\"email\":\"$EMAIL\",\"password\":\"$PASSWORD\"}")"
STATUS="$(echo "$RESP" | tail -1)"
BODY="$(echo "$RESP" | sed '$d')"
check "login returns session + profile" 200 "$STATUS" "$BODY"

# 6. phone-2fa status — works today, reports readiness
RESP="$(post phone-2fa '{"action":"status"}' "$TOKEN")"
STATUS="$(echo "$RESP" | tail -1)"
BODY="$(echo "$RESP" | sed '$d')"
check "phone-2fa status works" 200 "$STATUS" "$BODY"

# 7. phone-2fa enroll — gated until SMS credentials exist
RESP="$(post phone-2fa '{"action":"enroll","phone":"+254712345678"}' "$TOKEN")"
STATUS="$(echo "$RESP" | tail -1)"
BODY="$(echo "$RESP" | sed '$d')"
if [ "${KABO_PHONE_AUTH_ENABLED:-}" = "true" ]; then
  check "phone-2fa enroll (active)" 201 "$STATUS" "$BODY"
else
  check "phone-2fa enroll gated (ready & waiting)" 503 "$STATUS" "$BODY"
fi

# 8. phone-2fa without a token
RESP="$(post phone-2fa '{"action":"status"}')"
STATUS="$(echo "$RESP" | tail -1)"
BODY="$(echo "$RESP" | sed '$d')"
check "phone-2fa requires auth" 401 "$STATUS" "$BODY"

# 9. logout
RESP="$(post logout '{}' "$TOKEN")"
STATUS="$(echo "$RESP" | tail -1)"
BODY="$(echo "$RESP" | sed '$d')"
check "logout revokes session" 200 "$STATUS" "$BODY"

# 10. logout with an invalid token
RESP="$(post logout '{}' "not-a-real-token")"
STATUS="$(echo "$RESP" | tail -1)"
BODY="$(echo "$RESP" | sed '$d')"
check "logout rejects bad token" 401 "$STATUS" "$BODY"

echo
echo "== Result: $PASS passed, $FAIL failed =="
[ "$FAIL" -eq 0 ]
