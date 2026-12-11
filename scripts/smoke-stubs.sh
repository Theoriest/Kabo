#!/usr/bin/env bash
# Kabo integration stubs smoke test.
#
# The M-Pesa / SMS / AI Edge Functions are "ready and waiting": their
# contracts are fully implemented but gated on credentials. This test
# proves the contracts behave today: validation, permissions, dry-run
# composition, honest 503s and safe callback handling.
#
# Run:  supabase db reset && supabase functions serve --no-verify-jwt &
#       ./scripts/smoke-stubs.sh
set -u

SUPABASE_URL="${SUPABASE_URL:-http://127.0.0.1:54321}"
DB_HOST="${DB_HOST:-127.0.0.1}"
DB_PORT="${DB_PORT:-54322}"
export PGPASSWORD="${PGPASSWORD:-postgres}"
PSQL=(psql -h "$DB_HOST" -p "$DB_PORT" -U postgres -d postgres -v ON_ERROR_STOP=1 -qAt)

SHOP='33333333-3333-3333-3333-333333333333'
OUTSIDER='99999999-9999-9999-9999-999999999999'

PASS=0
FAIL=0

check() {
  local name="$1" want="$2" got="$3"
  if [ "$want" = "$got" ]; then
    PASS=$((PASS + 1)); echo "PASS  $name"
  else
    FAIL=$((FAIL + 1)); echo "FAIL  $name — expected [$want] got [$got]"
  fi
}

as_outsider() {
  "${PSQL[@]}" <<SQL
begin;
set local role authenticated;
set local request.jwt.claims = '{"sub":"$OUTSIDER","role":"authenticated","app_role":"owner"}';
$1
commit;
SQL
}

echo "== Kabo integration stubs smoke test =="

# ---- DB: isolation + append-only message log ----
# fixture rows (normally written by the integration functions)
"${PSQL[@]}" >/dev/null <<SQL
insert into payment_requests (shop_id, phone, amount)
values ('$SHOP', '+254712345678', 100);
insert into outbound_messages (shop_id, to_phone, body, purpose)
values ('$SHOP', '+254712345678', 'fixture', 'custom');
SQL
check "outsider sees no payment requests" "0" "$(as_outsider "select count(*) from payment_requests where shop_id='$SHOP';")"
check "outsider sees no messages" "0" "$(as_outsider "select count(*) from outbound_messages where shop_id='$SHOP';")"
OUT=$(as_outsider "update outbound_messages set body='tampered';" 2>&1 || true)
check "message log is append-only" "yes" "$(echo "$OUT" | grep -qF 'append-only' && echo yes || echo no)"

# ---- Edge Function contracts (skipped when not serving) ----
probe_code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 "$SUPABASE_URL/functions/v1/mpesa-stk" -X OPTIONS)
if [ "$probe_code" -lt 200 ] || [ "$probe_code" -ge 500 ]; then
  echo "SKIP  function checks (functions not serving on $SUPABASE_URL)"
  echo
  echo "== Result: $PASS passed, $FAIL failed =="
  [ "$FAIL" -eq 0 ]
  exit $?
fi

ANON="$(supabase status -o env 2>/dev/null | grep '^ANON_KEY=' | cut -d= -f2- | tr -d '"')"
TOKEN=$(curl -s -X POST "$SUPABASE_URL/functions/v1/login" \
  -H "apikey: $ANON" -H "Content-Type: application/json" \
  -d '{"email":"owner@demo.kabo.test","password":"demopass123"}' \
  | python3 -c 'import sys,json; print(json.load(sys.stdin)["data"]["session"]["access_token"])' 2>/dev/null || echo none)

post() { # post <fn> <json> [token] -> "status|body"
  local fn="$1" data="$2" tok="${3:-$TOKEN}"
  local auth=(-H "Authorization: Bearer $tok")
  [ "$tok" = "none" ] && auth=()
  curl -s -w '|%{http_code}' -X POST "$SUPABASE_URL/functions/v1/$fn" \
    -H "apikey: $ANON" -H "Content-Type: application/json" "${auth[@]}" -d "$data"
}

code() { echo "${1##*|}"; }
body() { echo "${1%|*}"; }

# mpesa-stk: auth + validation + gate
R=$(post mpesa-stk '{}' "none")
check "mpesa-stk requires auth" "401" "$(code "$R")"
R=$(post mpesa-stk "{\"shop_id\":\"$SHOP\",\"phone\":\"0712345678\",\"amount\":100}")
check "mpesa-stk rejects non-E.164 phone" "400" "$(code "$R")"
R=$(post mpesa-stk "{\"shop_id\":\"$SHOP\",\"phone\":\"+254712345678\",\"amount\":100}")
check "mpesa-stk is gated without Daraja creds" "503" "$(code "$R")"
check "mpesa-stk gate explains what is missing" "yes" "$(body "$R" | grep -qF 'DARAJA_' && echo yes || echo no)"
R=$(post mpesa-stk "{\"action\":\"status\",\"checkout_request_id\":\"ws_CO_unknown\"}")
check "mpesa-stk status for unknown request" "404" "$(code "$R")"

# mpesa-callback: unauthenticated but validated
R=$(curl -s -w '|%{http_code}' -X POST "$SUPABASE_URL/functions/v1/mpesa-callback" \
  -H "Content-Type: application/json" -d '{"Body":{"stkCallback":{"CheckoutRequestID":"ws_CO_unknown","ResultCode":0}}}')
check "callback acks unknown requests safely" "200" "$(code "$R")"
check "callback reports no match" "yes" "$(body "$R" | grep -qF '"matched":false' && echo yes || echo no)"
R=$(curl -s -w '|%{http_code}' -X POST "$SUPABASE_URL/functions/v1/mpesa-callback" \
  -H "Content-Type: application/json" -d '{"not":"a callback"}')
check "callback rejects non-Daraja payloads" "400" "$(code "$R")"

# sms-send: dry run composes, real send is gated
R=$(post sms-send "{\"shop_id\":\"$SHOP\",\"to\":\"+254722111222\",\"message\":\"Test\",\"dry_run\":true}")
check "sms dry run returns the message" "200" "$(code "$R")"
check "sms dry run echoes the body" "yes" "$(body "$R" | grep -qF 'Test' && echo yes || echo no)"
R=$(post sms-send "{\"shop_id\":\"$SHOP\",\"to\":\"+254722111222\",\"message\":\"Test\"}")
check "sms send is gated without AT creds" "503" "$(code "$R")"
R=$(post sms-send "{\"shop_id\":\"$SHOP\",\"event\":\"daily_summary\",\"dry_run\":true}")
check "sms composes the daily summary" "200" "$(code "$R")"

# daily-summary: dry run works with no credentials
R=$(post daily-summary "{\"shop_id\":\"$SHOP\"}" "$TOKEN")
check "daily summary dry run works" "200" "$(code "$R")"
check "daily summary reports its shop" "yes" "$(body "$R" | grep -qF "$SHOP" && echo yes || echo no)"

# ai-assistant: contract + gate
R=$(post ai-assistant "{\"shop_id\":\"$SHOP\"}")
check "ai validates the question" "400" "$(code "$R")"
R=$(post ai-assistant "{\"question\":\"What is Turnover Tax?\",\"lang\":\"en\"}")
check "ai is gated without an LLM key" "503" "$(code "$R")"
R=$(post ai-assistant "{\"question\":\"Turnover Tax?\",\"lang\":\"fr\"}")
check "ai rejects unsupported languages" "400" "$(code "$R")"

echo
echo "== Result: $PASS passed, $FAIL failed =="
[ "$FAIL" -eq 0 ]
