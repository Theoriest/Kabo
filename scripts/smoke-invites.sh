#!/usr/bin/env bash
# Kabo attendant-invite smoke test.
#
# Owner issues a one-time invite code; the attendant redeems it at
# signup bound to the nominated email; codes are single-use; a removed
# attendant loses all shop visibility through RLS while the account
# itself stays alive. Also covers change-password already lives in
# smoke-auth.sh — this file is the invite/membership flow.
#
# Usage:  ./scripts/smoke-invites.sh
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
OWNER_EMAIL="inv-owner-$STAMP@kabo.test"
ATT_EMAIL="inv-attendant-$STAMP@kabo.test"
OTHER_EMAIL="inv-other-$STAMP@kabo.test"
PASSWORD="invite1234"

check() { # check <name> <expected> <actual> [body]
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

echo "== Kabo invite smoke test against $FN =="

# 1. owner signup + login (chained, per the uniform-201 contract)
RESP="$(post signup "{\"email\":\"$OWNER_EMAIL\",\"password\":\"$PASSWORD\",\"full_name\":\"Invite Owner\",\"shop_name\":\"Invite Duka\"}")"
STATUS="$(echo "$RESP" | tail -1)"
BODY="$(echo "$RESP" | sed '$d')"
check "owner signup uniform 201" 201 "$STATUS" "$BODY"

RESP="$(post login "{\"email\":\"$OWNER_EMAIL\",\"password\":\"$PASSWORD\"}")"
STATUS="$(echo "$RESP" | tail -1)"
BODY="$(echo "$RESP" | sed '$d')"
check "owner login" 200 "$STATUS" "$BODY"
TOKEN="$(field 'd["data"]["session"]["access_token"]' "$BODY")"

RESP="$(rest GET "members?select=shop_id&limit=1" "$TOKEN")"
SHOP_ID="$(field 'd[0]["shop_id"] if d else "missing"' "$(echo "$RESP" | sed '$d')")"
check "owner has a shop" "uuid" \
  "$(python3 -c 'import sys,uuid; uuid.UUID(sys.argv[1]); print("uuid")' \
    "$SHOP_ID" 2>/dev/null || echo missing)"

# 2. issuing an invite requires a token
RESP="$(post invite-attendant "{\"shop_id\":\"$SHOP_ID\",\"email\":\"$ATT_EMAIL\"}")"
STATUS="$(echo "$RESP" | tail -1)"
BODY="$(echo "$RESP" | sed '$d')"
check "invite requires auth" 401 "$STATUS" "$BODY"

# 3. owner issues the invite — code shown exactly once
RESP="$(post invite-attendant "{\"shop_id\":\"$SHOP_ID\",\"email\":\"$ATT_EMAIL\"}" "$TOKEN")"
STATUS="$(echo "$RESP" | tail -1)"
BODY="$(echo "$RESP" | sed '$d')"
check "owner issues invite" 201 "$STATUS" "$BODY"
CODE="$(field 'd["data"].get("invite_code","missing")' "$BODY")"
if [ "${#CODE}" -eq 8 ]; then
  PASS=$((PASS + 1)); echo "PASS  invite code is 8 chars ($CODE)"
else
  FAIL=$((FAIL + 1)); echo "FAIL  invite code is 8 chars — got '$CODE'"
fi

# 4. attendant redeems the code (uniform 201, no session)
RESP="$(post signup "{\"email\":\"$ATT_EMAIL\",\"password\":\"$PASSWORD\",\"full_name\":\"Invite Attendant\",\"invite_code\":\"$CODE\"}")"
STATUS="$(echo "$RESP" | tail -1)"
BODY="$(echo "$RESP" | sed '$d')"
check "attendant signup with invite" 201 "$STATUS" "$BODY"
check "attendant signup hides session" "no" \
  "$(field '("yes" if any(k in d.get("data",{}) for k in ("session","user","shop")) else "no")' "$BODY")"

# 5. attendant logs in with role attendant
RESP="$(post login "{\"email\":\"$ATT_EMAIL\",\"password\":\"$PASSWORD\"}")"
STATUS="$(echo "$RESP" | tail -1)"
BODY="$(echo "$RESP" | sed '$d')"
check "attendant login" 200 "$STATUS" "$BODY"
ATOKEN="$(field 'd["data"]["session"]["access_token"]' "$BODY")"
ATT_UID="$(field 'd["data"]["user"]["id"]' "$BODY")"
check "attendant profile role" "attendant" \
  "$(field 'd["data"].get("profile",{}).get("role","missing")' "$BODY")"

# 6. membership row exists and is visible to the attendant
#    (RLS lets any shop member list all rows of the shop — scope to self)
RESP="$(rest GET "members?select=shop_id,role&user_id=eq.$ATT_UID" "$ATOKEN")"
STATUS="$(echo "$RESP" | tail -1)"
BODY="$(echo "$RESP" | sed '$d')"
check "attendant sees own membership" 200 "$STATUS" "$BODY"
check "attendant membership role" "attendant" \
  "$(field 'd[0].get("role","missing") if d else "missing"' "$BODY")"
check "attendant membership shop matches" "$SHOP_ID" \
  "$(field 'd[0].get("shop_id","missing") if d else "missing"' "$BODY")"

# 7. code reuse — same email (account now exists) → indistinguishable refusal
RESP="$(post signup "{\"email\":\"$ATT_EMAIL\",\"password\":\"otherpass1\",\"full_name\":\"Reuse\",\"invite_code\":\"$CODE\"}")"
STATUS="$(echo "$RESP" | tail -1)"
BODY="$(echo "$RESP" | sed '$d')"
check "code reuse (same email) refused" 403 "$STATUS" "$BODY"
check "code reuse error code" "invite_invalid" \
  "$(field 'd.get("error",{}).get("code","missing")' "$BODY")"

# 8. code reuse — different email → same refusal (email-bound)
RESP="$(post signup "{\"email\":\"$OTHER_EMAIL\",\"password\":\"$PASSWORD\",\"full_name\":\"Sniper\",\"invite_code\":\"$CODE\"}")"
STATUS="$(echo "$RESP" | tail -1)"
BODY="$(echo "$RESP" | sed '$d')"
check "code reuse (other email) refused" 403 "$STATUS" "$BODY"
check "wrong-email error code identical" "invite_invalid" \
  "$(field 'd.get("error",{}).get("code","missing")' "$BODY")"

# 9. a fresh invite bound to OTHER_EMAIL cannot be redeemed by ATT_EMAIL
RESP="$(post invite-attendant "{\"shop_id\":\"$SHOP_ID\",\"email\":\"$OTHER_EMAIL\"}" "$TOKEN")"
STATUS="$(echo "$RESP" | tail -1)"
BODY="$(echo "$RESP" | sed '$d')"
check "second invite issued" 201 "$STATUS" "$BODY"
CODE2="$(field 'd["data"].get("invite_code","missing")' "$BODY")"
RESP="$(post signup "{\"email\":\"$ATT_EMAIL\",\"password\":\"$PASSWORD\",\"full_name\":\"Bind\",\"invite_code\":\"$CODE2\"}")"
STATUS="$(echo "$RESP" | tail -1)"
BODY="$(echo "$RESP" | sed '$d')"
check "invite bound to nominated email" 403 "$STATUS" "$BODY"

# 10. an attendant cannot issue invites
RESP="$(post invite-attendant "{\"shop_id\":\"$SHOP_ID\",\"email\":\"$OTHER_EMAIL\"}" "$ATOKEN")"
STATUS="$(echo "$RESP" | tail -1)"
BODY="$(echo "$RESP" | sed '$d')"
check "attendant cannot invite" 403 "$STATUS" "$BODY"

# 11. owner removes the attendant (members row — the RLS kill switch;
#     delete policy: is_owner_of(shop_id) or self)
RESP="$(rest DELETE "members?shop_id=eq.$SHOP_ID&user_id=eq.$ATT_UID" "$TOKEN")"
STATUS="$(echo "$RESP" | tail -1)"
BODY="$(echo "$RESP" | sed '$d')"
case "$STATUS" in
  200|204)
    PASS=$((PASS + 1)); echo "PASS  owner removes attendant ($STATUS)"
    ;;
  *)
    FAIL=$((FAIL + 1)); echo "FAIL  owner removes attendant — got $STATUS"
    echo "      body: $(echo "$BODY" | head -c 300)"
    ;;
esac

# 12. removed attendant loses ALL shop visibility (RLS)
RESP="$(rest GET "shops?select=id" "$ATOKEN")"
STATUS="$(echo "$RESP" | tail -1)"
BODY="$(echo "$RESP" | sed '$d')"
check "removed attendant sees no shops" 200 "$STATUS" "$BODY"
check "removed attendant shop list empty" "[]" "$BODY"

RESP="$(rest GET "members?select=shop_id" "$ATOKEN")"
STATUS="$(echo "$RESP" | tail -1)"
BODY="$(echo "$RESP" | sed '$d')"
check "removed attendant membership list empty" "[]" "$BODY"

# 13. the account itself survives removal — owner can re-invite later
RESP="$(post login "{\"email\":\"$ATT_EMAIL\",\"password\":\"$PASSWORD\"}")"
STATUS="$(echo "$RESP" | tail -1)"
BODY="$(echo "$RESP" | sed '$d')"
check "removed attendant can still sign in" 200 "$STATUS" "$BODY"

# 14. owner's own access is unaffected
RESP="$(rest GET "shops?select=id" "$TOKEN")"
STATUS="$(echo "$RESP" | tail -1)"
BODY="$(echo "$RESP" | sed '$d')"
check "owner still sees own shop" 200 "$STATUS" "$BODY"
check "owner shop list has one shop" "1" \
  "$(field 'len(d)' "$BODY")"

echo
echo "== Result: $PASS passed, $FAIL failed =="
[ "$FAIL" -eq 0 ]
