#!/usr/bin/env bash
# Kabo auth API smoke test.
#
# Exercises signup (uniform anti-enumeration envelope), login, logout,
# password change and the phone-OTP 2FA endpoints against a running
# local Supabase stack (`supabase start` + `supabase functions serve`).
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
REST="$SUPABASE_URL/rest/v1"
STAMP="$(date +%s)"
EMAIL="smoke-$STAMP@kabo.test"
PASSWORD="smoke1234"
DUP_PASSWORD="dup4321smoke"
NEW_PASSWORD="newpass9876"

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

rest() { # rest <method> <path-and-query> [token] [json-body] -> "status\nbody"
  local method="$1" path="$2" token="${3:-}" body="${4:-}"
  local auth=(-H "apikey: $SUPABASE_ANON_KEY")
  [ -n "$token" ] && auth+=(-H "Authorization: Bearer $token")
  local data=()
  [ -n "$body" ] && data=(-H "Content-Type: application/json" -d "$body")
  curl -s -w '\n%{http_code}' -X "$method" "$REST/$path" \
    "${auth[@]}" "${data[@]}"
}

field() { # field <python-expr over data d> <body> -> value or marker
  python3 -c "import sys,json; d=json.load(sys.stdin); print($1)" \
    <<<"$2" 2>/dev/null || echo "parse_error"
}

echo "== Kabo auth API smoke test against $FN =="

# 1. signup — uniform envelope: no session/user/shop, client pointed at login
RESP="$(post signup "{\"email\":\"$EMAIL\",\"password\":\"$PASSWORD\",\"full_name\":\"Smoke Test\",\"shop_name\":\"Smoke Duka\"}")"
STATUS="$(echo "$RESP" | tail -1)"
BODY="$(echo "$RESP" | sed '$d')"
check "signup returns uniform 201" 201 "$STATUS" "$BODY"
check "signup hides session/user/shop" "no" \
  "$(field '("yes" if any(k in d.get("data",{}) for k in ("session","user","shop")) else "no")' "$BODY")"
check "signup points client at login" "login" \
  "$(field 'd.get("data",{}).get("next_step","missing")' "$BODY")"
FIRST_BODY="$BODY"

# 2. duplicate email — byte-identical response, nothing created, password untouched
RESP="$(post signup "{\"email\":\"$EMAIL\",\"password\":\"$DUP_PASSWORD\",\"full_name\":\"Dup\"}")"
STATUS="$(echo "$RESP" | tail -1)"
BODY="$(echo "$RESP" | sed '$d')"
check "duplicate signup returns the same 201" 201 "$STATUS" "$BODY"
check "duplicate response identical to first" "$FIRST_BODY" "$BODY"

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

# 5. login — happy path (the chained step after the uniform signup)
RESP="$(post login "{\"email\":\"$EMAIL\",\"password\":\"$PASSWORD\"}")"
STATUS="$(echo "$RESP" | tail -1)"
BODY="$(echo "$RESP" | sed '$d')"
check "login returns session + profile" 200 "$STATUS" "$BODY"
TOKEN="$(field 'd["data"]["session"]["access_token"]' "$BODY")"
check "login profile role is owner" "owner" \
  "$(field 'd["data"].get("profile",{}).get("role","missing")' "$BODY")"

# 6. the duplicate attempt's password must NOT have landed
RESP="$(post login "{\"email\":\"$EMAIL\",\"password\":\"$DUP_PASSWORD\"}")"
STATUS="$(echo "$RESP" | tail -1)"
BODY="$(echo "$RESP" | sed '$d')"
check "duplicate attempt password does not sign in" 401 \
  "$STATUS" "$BODY"

# 7. shop created during signup — fetched post-login through RLS
RESP="$(rest GET "members?select=shop_id&limit=1" "$TOKEN")"
STATUS="$(echo "$RESP" | tail -1)"
BODY="$(echo "$RESP" | sed '$d')"
check "owner can read own membership" 200 "$STATUS" "$BODY"
SHOP_ID="$(field 'd[0]["shop_id"] if d else "missing"' "$BODY")"
check "signup sets up the shop" "uuid" \
  "$(python3 -c 'import sys,uuid; uuid.UUID(sys.argv[1]); print("uuid")' \
    "$SHOP_ID" 2>/dev/null || echo missing)"

# 8. legacy role:"attendant" without an invite code is refused
RESP="$(post signup "{\"email\":\"rogue-$STAMP@kabo.test\",\"password\":\"$PASSWORD\",\"full_name\":\"Rogue\",\"role\":\"attendant\"}")"
STATUS="$(echo "$RESP" | tail -1)"
BODY="$(echo "$RESP" | sed '$d')"
check "attendant self-signup blocked" 403 "$STATUS" "$BODY"
check "attendant self-signup error code" "invite_required" \
  "$(field 'd.get("error",{}).get("code","missing")' "$BODY")"

# 9. legacy role:"owner" alongside an invite code is a contract error
RESP="$(post signup "{\"email\":\"conflict-$STAMP@kabo.test\",\"password\":\"$PASSWORD\",\"full_name\":\"Conflict\",\"role\":\"owner\",\"invite_code\":\"ABCDEFGH\"}")"
STATUS="$(echo "$RESP" | tail -1)"
BODY="$(echo "$RESP" | sed '$d')"
check "role owner + invite_code rejected" 400 "$STATUS" "$BODY"

# 10. kra_pin without shop_name is a contract error
RESP="$(post signup "{\"email\":\"kra-$STAMP@kabo.test\",\"password\":\"$PASSWORD\",\"full_name\":\"Kra\",\"kra_pin\":\"P051234567X\"}")"
STATUS="$(echo "$RESP" | tail -1)"
BODY="$(echo "$RESP" | sed '$d')"
check "kra_pin without shop_name rejected" 400 "$STATUS" "$BODY"

# 11. legacy explicit role:"owner" remains accepted
RESP="$(post signup "{\"email\":\"legacy-$STAMP@kabo.test\",\"password\":\"$PASSWORD\",\"full_name\":\"Legacy\",\"role\":\"owner\"}")"
STATUS="$(echo "$RESP" | tail -1)"
BODY="$(echo "$RESP" | sed '$d')"
check "legacy role owner still accepted" 201 "$STATUS" "$BODY"

# 12. phone-2fa status — works today, reports readiness
RESP="$(post phone-2fa '{"action":"status"}' "$TOKEN")"
STATUS="$(echo "$RESP" | tail -1)"
BODY="$(echo "$RESP" | sed '$d')"
check "phone-2fa status works" 200 "$STATUS" "$BODY"

# 13. phone-2fa enroll — gated until SMS credentials exist
RESP="$(post phone-2fa '{"action":"enroll","phone":"+254712345678"}' "$TOKEN")"
STATUS="$(echo "$RESP" | tail -1)"
BODY="$(echo "$RESP" | sed '$d')"
if [ "${KABO_PHONE_AUTH_ENABLED:-}" = "true" ]; then
  check "phone-2fa enroll (active)" 201 "$STATUS" "$BODY"
else
  check "phone-2fa enroll gated (ready & waiting)" 503 "$STATUS" "$BODY"
fi

# 14. phone-2fa without a token
RESP="$(post phone-2fa '{"action":"status"}')"
STATUS="$(echo "$RESP" | tail -1)"
BODY="$(echo "$RESP" | sed '$d')"
check "phone-2fa requires auth" 401 "$STATUS" "$BODY"

# 15. logout
RESP="$(post logout '{}' "$TOKEN")"
STATUS="$(echo "$RESP" | tail -1)"
BODY="$(echo "$RESP" | sed '$d')"
check "logout revokes session" 200 "$STATUS" "$BODY"

# 16. logout with an invalid token
RESP="$(post logout '{}' "not-a-real-token")"
STATUS="$(echo "$RESP" | tail -1)"
BODY="$(echo "$RESP" | sed '$d')"
check "logout rejects bad token" 401 "$STATUS" "$BODY"

# 17-20. change-password (fresh token — logout above revoked the old one)
RESP="$(post login "{\"email\":\"$EMAIL\",\"password\":\"$PASSWORD\"}")"
TOKEN="$(field 'd["data"]["session"]["access_token"]' "$(echo "$RESP" | sed '$d')")"

RESP="$(post change-password "{\"current_password\":\"wrongpass99\",\"new_password\":\"$NEW_PASSWORD\"}" "$TOKEN")"
STATUS="$(echo "$RESP" | tail -1)"
BODY="$(echo "$RESP" | sed '$d')"
check "change-password rejects wrong current" 400 "$STATUS" "$BODY"
check "change-password wrong-current code" "current_password_incorrect" \
  "$(field 'd.get("error",{}).get("code","missing")' "$BODY")"

RESP="$(post change-password "{\"current_password\":\"$PASSWORD\",\"new_password\":\"$PASSWORD\"}" "$TOKEN")"
STATUS="$(echo "$RESP" | tail -1)"
BODY="$(echo "$RESP" | sed '$d')"
check "change-password rejects identical password" 400 "$STATUS" "$BODY"

RESP="$(post change-password "{\"current_password\":\"$PASSWORD\",\"new_password\":\"$NEW_PASSWORD\"}" "$TOKEN")"
STATUS="$(echo "$RESP" | tail -1)"
BODY="$(echo "$RESP" | sed '$d')"
check "change-password succeeds" 200 "$STATUS" "$BODY"

RESP="$(post login "{\"email\":\"$EMAIL\",\"password\":\"$PASSWORD\"}")"
STATUS="$(echo "$RESP" | tail -1)"
BODY="$(echo "$RESP" | sed '$d')"
check "old password stops working" 401 "$STATUS" "$BODY"

RESP="$(post login "{\"email\":\"$EMAIL\",\"password\":\"$NEW_PASSWORD\"}")"
STATUS="$(echo "$RESP" | tail -1)"
BODY="$(echo "$RESP" | sed '$d')"
check "new password signs in" 200 "$STATUS" "$BODY"

echo
echo "== Result: $PASS passed, $FAIL failed =="
[ "$FAIL" -eq 0 ]
