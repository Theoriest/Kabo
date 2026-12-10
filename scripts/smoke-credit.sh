#!/usr/bin/env bash
# Kabo credit (duka book) smoke test.
#
# Covers shop credit end to end: customers, credit sales (no payment
# row), repayment allocation and caps, statements and balances,
# immutable repayment ledger, permissions and isolation.
#
# Run against a reset local stack:  supabase db reset && ./scripts/smoke-credit.sh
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

check() {
  local name="$1" want="$2" got="$3"
  if [ "$want" = "$got" ]; then
    PASS=$((PASS + 1)); echo "PASS  $name"
  else
    FAIL=$((FAIL + 1)); echo "FAIL  $name — expected [$want] got [$got]"
  fi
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

echo "== Kabo credit (duka book) smoke test =="

# ---- fixtures: a customer and something to sell ----
PRODUCT=$(as_user "$OWNER" "owner" "insert into products (shop_id, name, unit, cost_price, selling_price) values ('$SHOP', 'Credit Test Item', 'piece', 10, 20) returning id;")
as_user "$OWNER" "owner" "select record_stock_movement('$SHOP', '$PRODUCT', 'intake', 50, 10, 'fixtures');" >/dev/null
CUST=$(as_user "$OWNER" "owner" "insert into customers (shop_id, name, phone) values ('$SHOP', 'Wanjiku', '+254722000001') returning id;")
check "owner creates a customer" "uuid" "$(echo "$CUST" | python3 -c 'import sys,uuid; uuid.UUID(sys.stdin.read().strip()); print("uuid")' 2>/dev/null || echo missing)"
expect_fail "duplicate phone number rejected" "duplicate key" "$OWNER" "owner" \
  "insert into customers (shop_id, name, phone) values ('$SHOP', 'Twin', '+254722000001');"

# ---- credit sales ----
expect_fail "credit sale needs a customer" "credit sales need a customer" "$OWNER" "owner" \
  "select create_sale('$SHOP', '[{\"product_id\":\"$PRODUCT\",\"quantity\":1}]'::jsonb, 'credit');"
SALE_A=$(as_user "$OWNER" "owner" "select create_sale('$SHOP', '[{\"product_id\":\"$PRODUCT\",\"quantity\":2,\"unit_price\":20}]'::jsonb, 'credit', null, gen_random_uuid(), now(), '$CUST');")
SALE_A_ID=$(echo "$SALE_A" | python3 -c 'import sys,json; print(json.load(sys.stdin)["sale_id"])' 2>/dev/null || echo bad)
check "credit sale created" "credit" "$(echo "$SALE_A" | python3 -c 'import sys,json; print(json.load(sys.stdin)["payment_status"])')"
check "credit sale writes no payment row" "0" "$(as_user "$OWNER" "owner" "select count(*) from payments where sale_id='$SALE_A_ID';")"
check "credit sale receipt carries the customer" "Wanjiku" "$(as_user "$OWNER" "owner" "select snapshot->'customer'->>'name' from receipts where sale_id='$SALE_A_ID';")"

SALE_B=$(as_user "$ATTENDANT" "attendant" "select create_sale('$SHOP', '[{\"product_id\":\"$PRODUCT\",\"quantity\":1}]'::jsonb, 'credit', null, gen_random_uuid(), now(), '$CUST');")
SALE_B_ID=$(echo "$SALE_B" | python3 -c 'import sys,json; print(json.load(sys.stdin)["sale_id"])' 2>/dev/null || echo bad)
check "attendant can sell on credit" "credit" "$(echo "$SALE_B" | python3 -c 'import sys,json; print(json.load(sys.stdin)["payment_status"])')"

# ---- repayments ----
check "customer balance after two credit sales (40 + 20)" "60.00" "$(as_user "$OWNER" "owner" "select customer_balance('$CUST');")"
R1=$(as_user "$ATTENDANT" "attendant" "select record_repayment('$SHOP', '$CUST', 25, 'mpesa', null, 'REPAY1') ->> 'outstanding_balance';")
check "attendant collects a repayment" "35.00" "$R1"
expect_fail "overpayment is refused" "exceeds" "$OWNER" "owner" \
  "select record_repayment('$SHOP', '$CUST', 999, 'cash', null);"
R2=$(as_user "$OWNER" "owner" "select record_repayment('$SHOP', '$CUST', 15, 'cash', '$SALE_A_ID') ->> 'outstanding_balance';")
check "allocated repayment reduces the balance" "20.00" "$R2"
expect_fail "sale allocation cannot exceed its balance" "exceeds the sale balance" "$OWNER" "owner" \
  "select record_repayment('$SHOP', '$CUST', 30, 'cash', '$SALE_A_ID');"
R3=$(as_user "$OWNER" "owner" "select record_repayment('$SHOP', '$CUST', 20, 'cash', null) ->> 'outstanding_balance';")
check "final repayment settles the customer" "0.00" "$R3"
expect_fail "repayment on settled customer refused" "no outstanding balance" "$OWNER" "owner" \
  "select record_repayment('$SHOP', '$CUST', 5, 'cash', null);"

# ---- documents ----
check "repayment slip issued" "repayment" "$(as_user "$OWNER" "owner" "select receipt_type::text from receipts where customer_id='$CUST' and receipt_type='repayment' order by created_at limit 1;")"
expect_fail "repayment ledger is append-only" "append-only" "$OWNER" "owner" \
  "update credit_repayments set amount = 1 where customer_id='$CUST';"

# ---- statement ----
STMT=$(as_user "$OWNER" "owner" "select customer_statement('$CUST');")
read -r CRED REPD BAL <<<"$(echo "$STMT" | python3 -c '
import sys, json
d = json.load(sys.stdin)
print("%.2f %.2f %.2f" % (d["credit_total"], d["repaid_total"], d["balance"]))')"
check "statement credit total" "60.00" "$CRED"
check "statement repaid total" "60.00" "$REPD"
check "statement balance" "0.00" "$BAL"
check "statement lists the sales" "2" "$(echo "$STMT" | python3 -c 'import sys,json; print(len(json.load(sys.stdin)["sales"]))')"
check "customer_balances view works" "0.00" "$(as_user "$OWNER" "owner" "select balance from customer_balances where customer_id='$CUST';")"

# ---- permissions & isolation ----
SEEN=$(as_user "$OUTSIDER" "owner" "select count(*) from customers where shop_id='$SHOP';")
check "outsider sees no customers" "0" "$SEEN"
expect_fail "outsider cannot read statements" "not a member of this shop" "$OUTSIDER" "owner" \
  "select customer_statement('$CUST');"
# RLS silently skips rows the caller may not delete — assert survival.
as_user "$ATTENDANT" "attendant" "delete from customers where id='$CUST';" >/dev/null
check "attendant cannot delete customers" "1" "$(as_user "$OWNER" "owner" "select count(*) from customers where id='$CUST';")"
# The duka book keeps its history: repayments restrict deletion.
expect_fail "customers with repayment history are kept" "violates foreign key" "$OWNER" "owner" \
  "delete from customers where id='$CUST';"
CUST2=$(as_user "$OWNER" "owner" "insert into customers (shop_id, name) values ('$SHOP', 'Fresh Customer') returning id;")
check "owner deletes customers without history" "1" "$(as_user "$OWNER" "owner" "delete from customers where id='$CUST2' returning 1;")"

echo
echo "== Result: $PASS passed, $FAIL failed =="
[ "$FAIL" -eq 0 ]
