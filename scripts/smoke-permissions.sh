#!/usr/bin/env bash
# Kabo permissions smoke test.
#
# Proves the role matrix (docs/permissions.md) per operation:
# owner vs attendant on every contested action, plus the daily-summary
# shop-scoping regression (a user must never see other shops).
#
# Run:  supabase db reset && supabase functions serve --no-verify-jwt &
#       ./scripts/smoke-permissions.sh
set -u

SUPABASE_URL="${SUPABASE_URL:-http://127.0.0.1:54321}"
DB_HOST="${DB_HOST:-127.0.0.1}"
DB_PORT="${DB_PORT:-54322}"
export PGPASSWORD="${PGPASSWORD:-postgres}"
PSQL=(psql -h "$DB_HOST" -p "$DB_PORT" -U postgres -d postgres -v ON_ERROR_STOP=1 -qAt)

SHOP='33333333-3333-3333-3333-333333333333'
OWNER='11111111-1111-1111-1111-111111111111'
ATTENDANT='22222222-2222-2222-2222-222222222222'
OTHER_USER='aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'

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

as_user() {
  local uid="$1" app_role="$2" sql="$3"
  "${PSQL[@]}" <<SQL
begin;
set local role authenticated;
set local request.jwt.claims = '{"sub":"$uid","role":"authenticated","app_role":"$app_role"}';
$sql
commit;
SQL
}

expect_fail() {
  local name="$1" want_err="$2" uid="$3" role="$4" sql="$5"
  local out
  if out=$(as_user "$uid" "$role" "$sql" 2>&1); then
    FAIL=$((FAIL + 1)); echo "FAIL  $name — expected error, got success: $out"
  elif echo "$out" | grep -qF "$want_err"; then
    PASS=$((PASS + 1)); echo "PASS  $name"
  else
    FAIL=$((FAIL + 1)); echo "FAIL  $name — wrong error: $out"
  fi
}

echo "== Kabo permissions smoke test =="

# ---- expenses: owner-managed ----------------------------------------
# NOTE: RLS silently skips rows a caller may not touch, so "denied"
# means the data is unchanged (inserts raise loudly instead).
EXP=$(as_user "$OWNER" "owner" "insert into expenses (shop_id, category, amount) values ('$SHOP', 'Rent', 100) returning id;")
check "owner records expenses" "uuid" "$(echo "$EXP" | python3 -c 'import sys,uuid; uuid.UUID(sys.stdin.read().strip()); print("uuid")' 2>/dev/null || echo missing)"
expect_fail "attendant cannot record expenses" "row-level security" "$ATTENDANT" "attendant" \
  "insert into expenses (shop_id, category, amount) values ('$SHOP', 'Transport', 50);"
as_user "$ATTENDANT" "attendant" "update expenses set amount = 1 where id='$EXP';" >/dev/null
check "attendant cannot edit expenses" "100.00" "$(as_user "$OWNER" "owner" "select amount from expenses where id='$EXP';")"

# ---- financial reports: owner-only ----------------------------------
PNL=$(as_user "$OWNER" "owner" "select pnl('$SHOP', current_date - 7, current_date);")
check "owner reads the P&L" "yes" "$(echo "$PNL" | grep -q '"net_profit"' && echo yes || echo no)"
expect_fail "attendant cannot read the P&L" "only shop owners can view financial reports" "$ATTENDANT" "attendant" \
  "select pnl('$SHOP', current_date - 7, current_date);"

# ---- positive controls: attendants keep their core work -------------
check "attendant records stock intake" "yes" "$(as_user "$ATTENDANT" "attendant" "select case when record_stock_movement('$SHOP', (select id from products where shop_id='$SHOP' limit 1), 'intake', 1, null, 'matrix control') ->> 'movement_id' is not null then 'yes' else 'no' end;")"

# ---- Edge Function checks (skipped when not serving) ----------------
probe_code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 "$SUPABASE_URL/functions/v1/sms-send" -X OPTIONS)
if [ "$probe_code" -lt 200 ] || [ "$probe_code" -ge 500 ]; then
  echo "SKIP  function checks (functions not serving on $SUPABASE_URL)"
  echo
  echo "== Result: $PASS passed, $FAIL failed =="
  [ "$FAIL" -eq 0 ]
  exit $?
fi

ANON="$(supabase status -o env 2>/dev/null | grep '^ANON_KEY=' | cut -d= -f2- | tr -d '"')"
login() {
  curl -s -X POST "$SUPABASE_URL/functions/v1/login" \
    -H "apikey: $ANON" -H "Content-Type: application/json" \
    -d "{\"email\":\"$1\",\"password\":\"demopass123\"}" \
    | python3 -c 'import sys,json; print(json.load(sys.stdin)["data"]["session"]["access_token"])' 2>/dev/null || echo none
}
OWNER_TOK=$(login owner@demo.kabo.test)
ATT_TOK=$(login attendant@demo.kabo.test)

post() { # post <fn> <json> <token> -> "status|body"
  curl -s -w '|%{http_code}' -X POST "$SUPABASE_URL/functions/v1/$1" \
    -H "apikey: $ANON" -H "Content-Type: application/json" \
    -H "Authorization: Bearer $3" -d "$2"
}
code() { echo "${1##*|}"; }
body() { echo "${1%|*}"; }

# custom SMS costs money per send — owner-only
R=$(post sms-send "{\"shop_id\":\"$SHOP\",\"to\":\"+254722111222\",\"message\":\"hi\",\"dry_run\":true}" "$ATT_TOK")
check "attendant cannot send custom SMS" "403" "$(code "$R")"
R=$(post sms-send "{\"shop_id\":\"$SHOP\",\"to\":\"+254722111222\",\"message\":\"hi\",\"dry_run\":true}" "$OWNER_TOK")
check "owner passes the custom SMS permission" "200" "$(code "$R")"
R=$(post sms-send "{\"shop_id\":\"$SHOP\",\"event\":\"low_stock\",\"dry_run\":true}" "$ATT_TOK")
check "attendant keeps event messages (low stock)" "200" "$(code "$R")"

# ---- daily-summary shop scoping (leak regression) -------------------
# fixture: a second shop the caller does NOT belong to
"${PSQL[@]}" >/dev/null <<SQL
insert into auth.users (
  instance_id, id, aud, role, email, encrypted_password, email_confirmed_at,
  raw_app_meta_data, raw_user_meta_data,
  confirmation_token, recovery_token, email_change, email_change_token_new,
  email_change_token_current, phone_change, phone_change_token,
  reauthentication_token, created_at, updated_at
) values (
  '00000000-0000-0000-0000-000000000000',
  '$OTHER_USER', 'authenticated', 'authenticated',
  'other-owner@demo.kabo.test', extensions.crypt('demopass123', extensions.gen_salt('bf')),
  now(), '{"provider":"email","providers":["email"]}', '{"full_name":"Other","role":"owner"}',
  '', '', '', '', '', '', '', '', now(), now()
) on conflict (id) do nothing;
SQL
OTHER_SHOP=$(as_user "$OTHER_USER" "owner" "select create_shop('Other Peoples Duka', null, null, null) ->> 'shop_id';")

R=$(post daily-summary '{}' "$OWNER_TOK")
check "daily summary lists the caller's shop" "yes" "$(body "$R" | grep -qF "$SHOP" && echo yes || echo no)"
check "daily summary hides other shops" "yes" "$(body "$R" | grep -qF "$OTHER_SHOP" && echo no || echo yes)"
R=$(post daily-summary "{\"shop_id\":\"$OTHER_SHOP\"}" "$OWNER_TOK")
check "daily summary rejects foreign shops" "403" "$(code "$R")"

echo
echo "== Result: $PASS passed, $FAIL failed =="
[ "$FAIL" -eq 0 ]
