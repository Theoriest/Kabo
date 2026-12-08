#!/usr/bin/env bash
# Kabo database smoke test.
#
# Verifies the schema, row-level security and business functions by
# impersonating the seeded users through PostgREST-style JWT claims.
# Run against a freshly reset local stack:
#   supabase db reset && ./scripts/smoke-db.sh
#
# Env:  DB_HOST (default 127.0.0.1), DB_PORT (default 54322)
set -u

DB_HOST="${DB_HOST:-127.0.0.1}"
DB_PORT="${DB_PORT:-54322}"
export PGPASSWORD="${PGPASSWORD:-postgres}"
PSQL=(psql -h "$DB_HOST" -p "$DB_PORT" -U postgres -d postgres -v ON_ERROR_STOP=1 -qAt)

SHOP='33333333-3333-3333-3333-333333333333'
OWNER='11111111-1111-1111-1111-111111111111'
ATTENDANT='22222222-2222-2222-2222-222222222222'
SUGAR='44444444-0000-0000-0000-000000000001'
BREAD='44444444-0000-0000-0000-000000000005'

PASS=0
FAIL=0

# as_user <user_id> <role> <sql...> — runs SQL as that JWT identity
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

check() { # check <name> <expected> <actual>
  local name="$1" want="$2" got="$3"
  if [ "$want" = "$got" ]; then
    PASS=$((PASS + 1)); echo "PASS  $name"
  else
    FAIL=$((FAIL + 1)); echo "FAIL  $name — expected [$want] got [$got]"
  fi
}

expect_fail() { # expect_fail <name> <error_substring> <uid> <role> <sql>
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

echo "== Kabo database smoke test =="

# 1. create_shop as an authenticated user creates shop + owner membership
NEWT_SHOP_ID=$(as_user "$OWNER" "owner" "select create_shop('Test Duka', null, '+254700000009', null) ->> 'shop_id';")
check "create_shop returns a shop id" "uuid" "$(echo "$NEWT_SHOP_ID" | python3 -c 'import sys,uuid; uuid.UUID(sys.stdin.read().strip()); print("uuid")' 2>/dev/null || echo bad)"
OWNER_ROLE=$(PGPASSWORD=postgres "${PSQL[@]}" -c "select role from members where shop_id='$NEWT_SHOP_ID' and user_id='$OWNER';")
check "create_shop grants owner membership" "owner" "$OWNER_ROLE"

# 2. stock intake works for a member
INTAKE=$(as_user "$OWNER" "owner" "select record_stock_movement('$SHOP', '$BREAD', 'intake', 5, 55, 'test intake') ->> 'on_hand';")
check "intake adds stock" "34.000" "$INTAKE"

# 3. atomic sale: writes sale + items + ledger + payment, deducts stock
SALE=$(as_user "$ATTENDANT" "attendant" "select create_sale('$SHOP', '[{\"product_id\":\"$SUGAR\",\"quantity\":3}]'::jsonb, 'cash', null, gen_random_uuid()) ;")
SALE_ID=$(echo "$SALE" | python3 -c 'import sys,json; print(json.load(sys.stdin)["sale_id"])' 2>/dev/null || echo bad)
check "create_sale returns sale id" "uuid" "$(echo "$SALE_ID" | python3 -c 'import sys,uuid; uuid.UUID(sys.stdin.read().strip()); print("uuid")' 2>/dev/null || echo bad)"
SUGAR_LEFT=$(as_user "$OWNER" "owner" "select on_hand from product_stock where id='$SUGAR';")
check "sale deducts stock (18 - 3)" "15.000" "$SUGAR_LEFT"
ROWS=$(PGPASSWORD=postgres "${PSQL[@]}" -c "select (select count(*) from sale_items where sale_id='$SALE_ID')||'/'||(select count(*) from payments where sale_id='$SALE_ID')||'/'||(select count(*) from stock_movements where sale_id='$SALE_ID');")
check "sale writes items/payment/movements" "1/1/1" "$ROWS"

# 4. insufficient stock is rejected and writes nothing
BEFORE=$(PGPASSWORD=postgres "${PSQL[@]}" -c "select count(*) from sales where shop_id='$SHOP';")
expect_fail "overselling is rejected" "insufficient stock" "$OWNER" "owner" \
  "select create_sale('$SHOP', '[{\"product_id\":\"$BREAD\",\"quantity\":9999}]'::jsonb, 'cash');"
AFTER=$(PGPASSWORD=postgres "${PSQL[@]}" -c "select count(*) from sales where shop_id='$SHOP';")
check "failed sale writes nothing" "$BEFORE" "$AFTER"

# 5. offline sync: replaying the same client_uuid is a no-op
CLIENT_UUID="88888888-0000-0000-0000-000000000001"
R1=$(as_user "$OWNER" "owner" "select create_sale('$SHOP', '[{\"product_id\":\"$BREAD\",\"quantity\":1}]'::jsonb, 'mpesa', 'TEST123', '$CLIENT_UUID') ->> 'replayed';")
R2=$(as_user "$OWNER" "owner" "select create_sale('$SHOP', '[{\"product_id\":\"$BREAD\",\"quantity\":1}]'::jsonb, 'mpesa', 'TEST123', '$CLIENT_UUID') ->> 'replayed';")
check "first sync writes the sale" "false" "$R1"
check "replayed sync is a no-op" "true" "$R2"

# 6. attendants sell but cannot adjust stock
expect_fail "attendant cannot adjust stock" "only shop owners can adjust stock" "$ATTENDANT" "attendant" \
  "select record_stock_movement('$SHOP', '$SUGAR', 'adjustment', -1, null, 'nudge');"
ADJ=$(as_user "$OWNER" "owner" "select record_stock_movement('$SHOP', '$SUGAR', 'adjustment', -1, null, 'breakage') ->> 'on_hand';")
check "owner can adjust stock" "14.000" "$ADJ"
expect_fail "adjustment cannot go negative" "would make stock negative" "$OWNER" "owner" \
  "select record_stock_movement('$SHOP', '$SUGAR', 'adjustment', -9999, null, 'oops');"

# 7. append-only ledger
expect_fail "stock ledger is append-only" "append-only" "$OWNER" "owner" \
  "update stock_movements set quantity = 999 where product_id='$SUGAR';"

# 8. shop isolation: an outsider sees nothing and cannot act
OUTSIDER='99999999-9999-9999-9999-999999999999'
SEEN=$(as_user "$OUTSIDER" "owner" "select count(*) from products where shop_id='$SHOP';")
check "outsider sees no products" "0" "$SEEN"
expect_fail "outsider cannot sell" "not a member of this shop" "$OUTSIDER" "owner" \
  "select create_sale('$SHOP', '[{\"product_id\":\"$SUGAR\",\"quantity\":1}]'::jsonb, 'cash');"

# 9. P&L for the shop (seeded sales 850 rev / 165 gross, + test sales,
#    minus 5800 expenses)
PNL=$(as_user "$OWNER" "owner" "select pnl('$SHOP', current_date - 7, current_date);")
read -r REV GP NET <<<"$(echo "$PNL" | python3 -c '
import sys, json
d = json.load(sys.stdin)
print("%.2f %.2f %.2f" % (d["revenue"], d["gross_profit"], d["net_profit"]))')"
check "pnl revenue (850 + test sales)" "1370.00" "$REV"
check "pnl gross profit" "270.00" "$GP"
check "pnl net profit (gross - 5800 expenses)" "-5530.00" "$NET"

# 10. role changes are blocked for ordinary users (self-escalation)
expect_fail "role self-escalation is blocked" "privileged services" "$ATTENDANT" "attendant" \
  "update profiles set role='owner' where id='$ATTENDANT';"

echo
echo "== Result: $PASS passed, $FAIL failed =="
[ "$FAIL" -eq 0 ]
