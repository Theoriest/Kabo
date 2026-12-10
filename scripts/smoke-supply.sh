#!/usr/bin/env bash
# Kabo supply orders smoke test.
#
# Covers the shop-to-shop delivery scenario end to end as impersonated
# JWT users: draft -> issue (supplier stock deducted, invoice issued) ->
# QR scan claim -> per-line acceptance (receiver intake at invoice cost,
# shortfalls returned, supplier sale recognised) -> payment -> completed,
# plus rejection, isolation and draft-only deletion.
#
# Run against a reset local stack:  supabase db reset && ./scripts/smoke-supply.sh
# Env:  DB_HOST (default 127.0.0.1), DB_PORT (default 54322)
set -u

DB_HOST="${DB_HOST:-127.0.0.1}"
DB_PORT="${DB_PORT:-54322}"
export PGPASSWORD="${PGPASSWORD:-postgres}"
PSQL=(psql -h "$DB_HOST" -p "$DB_PORT" -U postgres -d postgres -v ON_ERROR_STOP=1 -qAt)

SHOP='33333333-3333-3333-3333-333333333333'          # seeded: receiver
OWNER='11111111-1111-1111-1111-111111111111'
ATTENDANT='22222222-2222-2222-2222-222222222222'
OUTSIDER='99999999-9999-9999-9999-999999999999'
SUPPLIER_USER='aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'  # test supplier shop owner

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

echo "== Kabo supply orders smoke test =="

# ---- fixture: a supplier shop (a normal Kabo shop) with stock ----
"${PSQL[@]}" >/dev/null <<SQL
insert into auth.users (
  instance_id, id, aud, role, email, encrypted_password, email_confirmed_at,
  raw_app_meta_data, raw_user_meta_data,
  confirmation_token, recovery_token, email_change, email_change_token_new,
  email_change_token_current, phone_change, phone_change_token,
  reauthentication_token, created_at, updated_at
) values (
  '00000000-0000-0000-0000-000000000000',
  '$SUPPLIER_USER', 'authenticated', 'authenticated',
  'supplier@demo.kabo.test', extensions.crypt('demopass123', extensions.gen_salt('bf')),
  now(), '{"provider":"email","providers":["email"]}',
  '{"full_name":"Wholesaler","role":"owner"}',
  '', '', '', '', '', '', '', '', now(), now()
) on conflict (id) do nothing;
insert into auth.identities (
  id, user_id, provider_id, identity_data, provider,
  last_sign_in_at, created_at, updated_at
) values (
  gen_random_uuid(), '$SUPPLIER_USER', '$SUPPLIER_USER',
  '{"sub":"$SUPPLIER_USER","email":"supplier@demo.kabo.test","email_verified":true}',
  'email', now(), now(), now()
) on conflict (id) do nothing;
SQL

SUPPLIER_SHOP=$(as_user "$SUPPLIER_USER" "owner" "select create_shop('Test Wholesale Ltd', null, '+254711000000', null) ->> 'shop_id';")
check "fixture: supplier shop created" "uuid" "$(echo "$SUPPLIER_SHOP" | python3 -c 'import sys,uuid; uuid.UUID(sys.stdin.read().strip()); print("uuid")' 2>/dev/null || echo missing)"

P1=$(as_user "$SUPPLIER_USER" "owner" "insert into products (shop_id, name, unit, cost_price, selling_price) values ('$SUPPLIER_SHOP', 'Wholesale Sugar 1kg', 'kg', 100, 130) returning id;")
P2=$(as_user "$SUPPLIER_USER" "owner" "insert into products (shop_id, barcode, name, unit, cost_price, selling_price) values ('$SUPPLIER_SHOP', '9998887770001', 'Wholesale Salt 1kg', 'kg', 40, 55) returning id;")
as_user "$SUPPLIER_USER" "owner" "select record_stock_movement('$SUPPLIER_SHOP', '$P1', 'intake', 20, 100, 'from mill');" >/dev/null
as_user "$SUPPLIER_USER" "owner" "select record_stock_movement('$SUPPLIER_SHOP', '$P2', 'intake', 10, 40, 'from depot');" >/dev/null

# ---- create + issue ----
ORDER=$(as_user "$SUPPLIER_USER" "owner" "select create_supply_order('$SUPPLIER_SHOP', '[{\"product_id\":\"$P1\",\"quantity\":10},{\"product_id\":\"$P2\",\"quantity\":5}]'::jsonb, 'DN-001', 'delivery to duka');")
ORDER_ID=$(echo "$ORDER" | python3 -c 'import sys,json; print(json.load(sys.stdin)["supply_order_id"])' 2>/dev/null || echo bad)
QR=$(echo "$ORDER" | python3 -c 'import sys,json; print(json.load(sys.stdin)["qr_token"])' 2>/dev/null || echo bad)
check "draft order total (10x130 + 5x55)" "1575.00" "$(as_user "$SUPPLIER_USER" "owner" "select total_amount from supply_orders where id='$ORDER_ID';")"

expect_fail "oversupplied draft cannot be issued" "insufficient stock" "$SUPPLIER_USER" "owner" \
  "select issue_supply_order((select create_supply_order('$SUPPLIER_SHOP', '[{\"product_id\":\"$P1\",\"quantity\":999}]'::jsonb) ->> 'supply_order_id')::uuid);"

ISSUED=$(as_user "$SUPPLIER_USER" "owner" "select issue_supply_order('$ORDER_ID');")
check "issue deducts supplier stock (20-10)" "10.000" "$(as_user "$SUPPLIER_USER" "owner" "select on_hand from product_stock where id='$P1';")"
INV_DOC=$(echo "$ISSUED" | python3 -c 'import sys,json; print(json.load(sys.stdin)["document_number"])' 2>/dev/null || echo bad)
check "issue writes the supply invoice" "uuid" "$(echo "$ISSUED" | python3 -c 'import sys,json; print(json.load(sys.stdin)["receipt_id"])' 2>/dev/null | python3 -c 'import sys,uuid; uuid.UUID(sys.stdin.read().strip()); print("uuid")' 2>/dev/null || echo missing)"
expect_fail "issued order cannot be re-issued" "only draft orders can be issued" "$SUPPLIER_USER" "owner" \
  "select issue_supply_order('$ORDER_ID');"

# ---- QR scan binds the receiving shop ----
RESOLVED=$(as_user "$OWNER" "owner" "select resolve_supply_order('$QR'::uuid, '$SHOP');")
check "scan claims the order for the shop" "claimed" "$(as_user "$OWNER" "owner" "select status from supply_orders where id='$ORDER_ID';")"
check "scan returns the invoice lines" "2" "$(echo "$RESOLVED" | python3 -c 'import sys,json; print(len(json.load(sys.stdin)["items"]))')"
expect_fail "another shop cannot claim a claimed order" "claimed by another shop" "$SUPPLIER_USER" "owner" \
  "select resolve_supply_order('$QR'::uuid, '$SUPPLIER_SHOP');"

# ---- per-line acceptance ----
SUGAR_ITEM=$(as_user "$OWNER" "owner" "select id from supply_order_items where supply_order_id='$ORDER_ID' and product_name='Wholesale Sugar 1kg';")
SALT_ITEM=$(as_user "$OWNER" "owner" "select id from supply_order_items where supply_order_id='$ORDER_ID' and product_name='Wholesale Salt 1kg';")
ACC=$(as_user "$OWNER" "owner" "select accept_supply_order('$ORDER_ID', '[{\"item_id\":\"$SUGAR_ITEM\",\"quantity\":9},{\"item_id\":\"$SALT_ITEM\",\"quantity\":5}]'::jsonb);")
check "accepted amount (9x130 + 5x55)" "1445.00" "$(echo "$ACC" | python3 -c 'import sys,json; print("%.2f" % json.load(sys.stdin)["accepted_amount"])')"
check "supplier sale recognised at accepted total" "1445.00" "$(as_user "$SUPPLIER_USER" "owner" "select total_amount from sales where id=(select sale_id from supply_orders where id='$ORDER_ID');")"
check "receiver intake at invoice cost (9x130 + 5x55)" "1445.00" "$(as_user "$OWNER" "owner" "select round(sum(quantity*unit_cost),2) from stock_movements where shop_id='$SHOP' and supply_order_id='$ORDER_ID' and movement_type='intake';")"
check "shortfall returned to supplier stock (20-10+1)" "11.000" "$(as_user "$SUPPLIER_USER" "owner" "select on_hand from product_stock where id='$P1';")"
check "receiver catalogue product auto-created by barcode" "1" "$(as_user "$OWNER" "owner" "select count(*) from products where shop_id='$SHOP' and barcode='9998887770001';")"
check "goods-received note issued" "uuid" "$(echo "$ACC" | python3 -c 'import sys,json; print(json.load(sys.stdin)["receipt_id"])' 2>/dev/null | python3 -c 'import sys,uuid; uuid.UUID(sys.stdin.read().strip()); print("uuid")' 2>/dev/null || echo missing)"
expect_fail "accepted order cannot be accepted again" "must be claimed" "$OWNER" "owner" \
  "select accept_supply_order('$ORDER_ID', null);"

# ---- payment (owner only, manual) ----
expect_fail "attendant cannot pay the supplier" "only shop owners can pay" "$ATTENDANT" "attendant" \
  "select pay_supply_order('$ORDER_ID', 500, 'mpesa', 'PAY1');"
check "partial payment keeps the order open" "accepted" "$(as_user "$OWNER" "owner" "select pay_supply_order('$ORDER_ID', 1000, 'cash', null) ->> 'status';")"
check "balance after partial payment" "445.00" "$(as_user "$OWNER" "owner" "select balance from supply_order_balances where supply_order_id='$ORDER_ID';")"
expect_fail "overpayment is rejected" "exceeds the outstanding balance" "$OWNER" "owner" \
  "select pay_supply_order('$ORDER_ID', 9999, 'cash', null);"
check "final payment completes the order" "completed" "$(as_user "$OWNER" "owner" "select pay_supply_order('$ORDER_ID', 445, 'mpesa', 'PAY2') ->> 'status';")"

# ---- rejection flow: everything returns to the supplier ----
SALT_AT_START=$(as_user "$SUPPLIER_USER" "owner" "select on_hand from product_stock where id='$P2';")
ORDER2=$(as_user "$SUPPLIER_USER" "owner" "select create_supply_order('$SUPPLIER_SHOP', '[{\"product_id\":\"$P2\",\"quantity\":4}]'::jsonb, 'DN-002', null);")
ORDER2_ID=$(echo "$ORDER2" | python3 -c 'import sys,json; print(json.load(sys.stdin)["supply_order_id"])' 2>/dev/null || echo bad)
QR2=$(echo "$ORDER2" | python3 -c 'import sys,json; print(json.load(sys.stdin)["qr_token"])' 2>/dev/null || echo bad)
as_user "$SUPPLIER_USER" "owner" "select issue_supply_order('$ORDER2_ID');" >/dev/null
check "issue deducts (4 sacks out)" "$(python3 -c "print(f'{float(\"$SALT_AT_START\")-4:.3f}')")" "$(as_user "$SUPPLIER_USER" "owner" "select on_hand from product_stock where id='$P2';")"
expect_fail "supplier cannot scan its own order" "your own supply order" "$SUPPLIER_USER" "owner" \
  "select resolve_supply_order('$QR2'::uuid, '$SUPPLIER_SHOP');"
as_user "$OWNER" "owner" "select resolve_supply_order('$QR2'::uuid, '$SHOP');" >/dev/null
check "rejection returns all goods to the supplier" "rejected" "$(as_user "$OWNER" "owner" "select reject_supply_order('$ORDER2_ID', 'damaged') ->> 'status';")"
check "stock restored after rejection" "$SALT_AT_START" "$(as_user "$SUPPLIER_USER" "owner" "select on_hand from product_stock where id='$P2';")"

# ---- deletion is draft-only, owner-only ----
ORDER3=$(as_user "$SUPPLIER_USER" "owner" "select create_supply_order('$SUPPLIER_SHOP', '[{\"product_id\":\"$P1\",\"quantity\":1}]'::jsonb) ->> 'supply_order_id';")
expect_fail "attendant cannot delete drafts" "only shop owners can delete" "$ATTENDANT" "attendant" \
  "select delete_supply_order('$ORDER3');" || true
check "owner deletes a draft" "true" "$(as_user "$SUPPLIER_USER" "owner" "select delete_supply_order('$ORDER3') ->> 'deleted';")"
expect_fail "issued orders cannot be deleted" "only draft orders can be deleted" "$SUPPLIER_USER" "owner" \
  "select delete_supply_order('$ORDER2_ID');"

# ---- isolation ----
SEEN=$(as_user "$OUTSIDER" "owner" "select count(*) from supply_orders where id in ('$ORDER_ID','$ORDER2_ID');")
check "outsider sees no supply orders" "0" "$SEEN"
expect_fail "outsider cannot resolve a scan" "not a member of this shop" "$OUTSIDER" "owner" \
  "select resolve_supply_order('$QR'::uuid, '$SHOP');"

echo
echo "== Result: $PASS passed, $FAIL failed =="
[ "$FAIL" -eq 0 ]
