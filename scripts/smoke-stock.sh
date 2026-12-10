#!/usr/bin/env bash
# Kabo stock CRUD smoke test.
#
# Exercises every stock-table CRUD operation as impersonated JWT users
# (the way the API endpoints will call them via PostgREST/RPC):
#   C  product insert, stock intake            R  stock levels, history, isolation
#   U  price/barcode/active guards, adjustments D  guarded delete vs archive
# Also covers the payment-update hardening (reference-only edits).
#
# Run against a reset local stack:  supabase db reset && ./scripts/smoke-stock.sh
# Env:  DB_HOST (default 127.0.0.1), DB_PORT (default 54322)
set -u

DB_HOST="${DB_HOST:-127.0.0.1}"
DB_PORT="${DB_PORT:-54322}"
export PGPASSWORD="${PGPASSWORD:-postgres}"
PSQL=(psql -h "$DB_HOST" -p "$DB_PORT" -U postgres -d postgres -v ON_ERROR_STOP=1 -qAt)

SHOP='33333333-3333-3333-3333-333333333333'
OWNER='11111111-1111-1111-1111-111111111111'
ATTENDANT='22222222-2222-2222-2222-222222222222'
OUTSIDER='99999999-9999-9999-9999-999999999999'

PASS=0
FAIL=0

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

echo "== Kabo stock CRUD smoke test =="

# ---- fixtures: two products (one with movements, one without) ----
WITH_MOVES=$(as_user "$OWNER" "owner" "insert into products (shop_id, name, unit, cost_price, selling_price, reorder_level) values ('$SHOP', 'Smoke Stock Item', 'piece', 10, 20, 2) returning id;")
NO_MOVES=$(as_user "$OWNER" "owner" "insert into products (shop_id, name, unit, cost_price, selling_price, reorder_level) values ('$SHOP', 'Smoke Empty Item', 'piece', 5, 8, 0) returning id;")

# ---- C: create ----
# 1. owner intake
INTAKE=$(as_user "$OWNER" "owner" "select record_stock_movement('$SHOP', '$WITH_MOVES', 'intake', 10, 10, 'first delivery') ->> 'on_hand';")
check "C: owner records intake" "10.000" "$INTAKE"

# 2. attendant intake
INTAKE2=$(as_user "$ATTENDANT" "attendant" "select record_stock_movement('$SHOP', '$WITH_MOVES', 'intake', 5, 10, 'second delivery') ->> 'on_hand';")
check "C: attendant records intake" "15.000" "$INTAKE2"

# 3. attendant may add a product (new barcode at stock intake)
NEWP=$(as_user "$ATTENDANT" "attendant" "insert into products (shop_id, name, unit, cost_price, selling_price) values ('$SHOP', 'Smoke Attendant Item', 'piece', 1, 2) returning id;")
check "C: attendant adds product" "uuid" "$(echo "$NEWP" | python3 -c 'import sys,uuid; uuid.UUID(sys.stdin.read().strip()); print("uuid")' 2>/dev/null || echo missing)"

# 4. duplicate barcode is rejected by the unique index
expect_fail "C: duplicate barcode rejected" "duplicate key" "$OWNER" "owner" \
  "insert into products (shop_id, barcode, name, unit, selling_price) values ('$SHOP', '6001240100011', 'Clash', 'piece', 1);"

# ---- R: read ----
# 5. derived stock level and low-stock flag (reorder_level is 2, on hand 15)
STOCK=$(as_user "$OWNER" "owner" "select on_hand||'|'||low_stock from product_stock where id='$WITH_MOVES';")
check "R: product_stock shows balance + low_stock flag" "15.000|false" "$STOCK"

# 6. movement history with running balance
HIST=$(as_user "$OWNER" "owner" "select count(*)||'|'||max(running_on_hand) from product_stock_history where product_id='$WITH_MOVES';")
check "R: history rows + running balance" "2|15.000" "$HIST"

# 7. shop isolation on reads
SEEN=$(as_user "$OUTSIDER" "owner" "select count(*) from product_stock_history where shop_id='$SHOP';")
check "R: outsider sees no history" "0" "$SEEN"

# ---- U: update ----
# 8. attendant cannot change prices
expect_fail "U: attendant cannot change selling price" "only shop owners" "$ATTENDANT" "attendant" \
  "update products set selling_price = 99 where id='$WITH_MOVES';"
PRICE=$(as_user "$OWNER" "owner" "update products set selling_price = 25 where id='$WITH_MOVES' returning selling_price;")
check "U: owner changes selling price" "25.00" "$PRICE"

# 9. attendant can still maintain name/unit/reorder_level
REORDER=$(as_user "$ATTENDANT" "attendant" "update products set reorder_level = 4 where id='$WITH_MOVES' returning reorder_level;")
check "U: attendant changes reorder level" "4.000" "$REORDER"

# 10. archiving is owner-only
expect_fail "U: attendant cannot archive product" "only shop owners" "$ATTENDANT" "attendant" \
  "update products set is_active = false where id='$WITH_MOVES';"
ARCHIVED=$(as_user "$OWNER" "owner" "update products set is_active = false where id='$WITH_MOVES' returning is_active;")
check "U: owner archives product" "f" "$ARCHIVED"

# ---- D: delete ----
# 11. products with ledger history cannot be hard-deleted
expect_fail "D: product with movements cannot be deleted" "archive it" "$OWNER" "owner" \
  "select delete_product('$WITH_MOVES');"

# 12. deletion is owner-only
expect_fail "D: attendant cannot delete product" "only shop owners" "$ATTENDANT" "attendant" \
  "select delete_product('$NO_MOVES');"

# 13. a product with no movements deletes cleanly
DELETED=$(as_user "$OWNER" "owner" "select delete_product('$NO_MOVES') ->> 'deleted';")
check "D: product without movements deletes" "true" "$DELETED"

# ---- payment hardening (fix) ----
# 14. amounts are immutable after the sale, references may be corrected.
#     Sell from $NEWP ($WITH_MOVES is archived by now, and archived
#     products cannot be sold).
as_user "$OWNER" "owner" "select record_stock_movement('$SHOP', '$NEWP', 'intake', 5, 1, 'restock');" >/dev/null
SALE=$(as_user "$OWNER" "owner" "select create_sale('$SHOP', '[{\"product_id\":\"$NEWP\",\"quantity\":2,\"unit_price\":2}]'::jsonb, 'mpesa', null, gen_random_uuid());")
SALE_ID=$(echo "$SALE" | python3 -c 'import sys,json; print(json.load(sys.stdin)["sale_id"])' 2>/dev/null || echo bad)
expect_fail "payment amount cannot be changed" "only the reference" "$OWNER" "owner" \
  "update payments set amount = 1 where sale_id='$SALE_ID';"
REF=$(as_user "$OWNER" "owner" "update payments set reference = 'SMOKE123' where sale_id='$SALE_ID' returning reference;")
check "payment reference can be typed in later" "SMOKE123" "$REF"

echo
echo "== Result: $PASS passed, $FAIL failed =="
[ "$FAIL" -eq 0 ]
