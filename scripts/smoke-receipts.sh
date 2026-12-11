#!/usr/bin/env bash
# Kabo receipts smoke test.
#
# Verifies the receipts + templates layer as impersonated JWT users:
# documents are issued atomically with sales, snapshots are faithful,
# numbering is per shop+type, documents are immutable, template
# management is owner-only, and read isolation holds.
# When the Edge Functions are serving, also checks receipt-render.
#
# Run against a reset local stack:  supabase db reset && ./scripts/smoke-receipts.sh
# Env:  DB_HOST (default 127.0.0.1), DB_PORT (default 54322)
set -u

DB_HOST="${DB_HOST:-127.0.0.1}"
DB_PORT="${DB_PORT:-54322}"
export PGPASSWORD="${PGPASSWORD:-postgres}"
PSQL=(psql -h "$DB_HOST" -p "$DB_PORT" -U postgres -d postgres -v ON_ERROR_STOP=1 -qAt)

SUPABASE_URL="${SUPABASE_URL:-http://127.0.0.1:54321}"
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

echo "== Kabo receipts smoke test =="

# ---- fixture: a product to sell ----
PRODUCT=$(as_user "$OWNER" "owner" "insert into products (shop_id, name, unit, cost_price, selling_price) values ('$SHOP', 'Receipt Test Item', 'piece', 10, 20) returning id;")
as_user "$OWNER" "owner" "select record_stock_movement('$SHOP', '$PRODUCT', 'intake', 50, 10, 'fixtures');" >/dev/null

# ---- documents are issued with the sale ----
SALE1=$(as_user "$OWNER" "owner" "select create_sale('$SHOP', '[{\"product_id\":\"$PRODUCT\",\"quantity\":2,\"unit_price\":20}]'::jsonb, 'cash', null, gen_random_uuid());")
SALE1_ID=$(echo "$SALE1" | python3 -c 'import sys,json; print(json.load(sys.stdin)["sale_id"])' 2>/dev/null || echo bad)
RECEIPT1_ID=$(echo "$SALE1" | python3 -c 'import sys,json; print(json.load(sys.stdin)["receipt_id"])' 2>/dev/null || echo bad)
DOC1=$(echo "$SALE1" | python3 -c 'import sys,json; print(json.load(sys.stdin)["document_number"])' 2>/dev/null || echo bad)
check "create_sale issues a receipt id" "uuid" "$(echo "$RECEIPT1_ID" | python3 -c 'import sys,uuid; uuid.UUID(sys.stdin.read().strip()); print("uuid")' 2>/dev/null || echo missing)"
check "document number is a positive integer" "yes" "$(echo "$DOC1" | grep -qE '^[1-9][0-9]*$' && echo yes || echo no)"

# ---- snapshot is faithful ----
SNAP=$(as_user "$OWNER" "owner" "select jsonb_array_length(snapshot->'items')||'|'||(snapshot->'totals'->>'total')||'|'||(snapshot->'shop'->>'name') from receipts where id='$RECEIPT1_ID';")
check "snapshot holds items, total and shop" "1|40.00|Mama Njeri's Duka" "$SNAP"

# ---- numbering is sequential per shop+type ----
SALE2=$(as_user "$OWNER" "owner" "select create_sale('$SHOP', '[{\"product_id\":\"$PRODUCT\",\"quantity\":1,\"unit_price\":20}]'::jsonb, 'mpesa', 'RCPT123', gen_random_uuid());")
DOC2=$(echo "$SALE2" | python3 -c 'import sys,json; print(json.load(sys.stdin)["document_number"])' 2>/dev/null || echo bad)
check "document numbers increment by one" "$((DOC1 + 1))" "$DOC2"

# ---- documents are immutable ----
expect_fail "receipts cannot be edited" "immutable" "$OWNER" "owner" \
  "update receipts set snapshot = '{}'::jsonb where id='$RECEIPT1_ID';"
expect_fail "receipts cannot be deleted" "immutable" "$OWNER" "owner" \
  "delete from receipts where id='$RECEIPT1_ID';"

# ---- templates are owner-managed ----
# Clear any default from a previous run (one default per shop is a rule).
as_user "$OWNER" "owner" "update receipt_templates set is_default = false where shop_id='$SHOP';" >/dev/null
TPL=$(as_user "$OWNER" "owner" "insert into receipt_templates (shop_id, name, config, paper_width_mm, language, is_default) values ('$SHOP', 'Classic 80mm', '{\"footer_lines\":[\"Karibu tena\"]}'::jsonb, 80, 'sw', true) returning id;")
check "owner creates a template" "uuid" "$(echo "$TPL" | python3 -c 'import sys,uuid; uuid.UUID(sys.stdin.read().strip()); print("uuid")' 2>/dev/null || echo missing)"
expect_fail "attendant cannot create templates" "row-level security" "$ATTENDANT" "attendant" \
  "insert into receipt_templates (shop_id, name) values ('$SHOP', 'Nope');"
expect_fail "only one default template per shop" "duplicate key" "$OWNER" "owner" \
  "insert into receipt_templates (shop_id, name, is_default) values ('$SHOP', 'Second', true);"

# ---- new sales pick up the default template ----
SALE3=$(as_user "$ATTENDANT" "attendant" "select create_sale('$SHOP', '[{\"product_id\":\"$PRODUCT\",\"quantity\":1}]'::jsonb, 'cash', null, gen_random_uuid());")
R3=$(echo "$SALE3" | python3 -c 'import sys,json; print(json.load(sys.stdin)["receipt_id"])' 2>/dev/null || echo bad)
T3=$(as_user "$OWNER" "owner" "select coalesce(template_id::text, 'none') from receipts where id='$R3';")
check "new receipts use the default template" "$TPL" "$T3"

# ---- isolation ----
SEEN=$(as_user "$OUTSIDER" "owner" "select count(*) from receipts where shop_id='$SHOP';")
check "outsider sees no receipts" "0" "$SEEN"

# ---- Edge Function render (skipped when functions are not serving) ----
probe_code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 "$SUPABASE_URL/functions/v1/receipt-render" -X OPTIONS)
if [ "$probe_code" -ge 200 ] && [ "$probe_code" -lt 500 ]; then
  ANON="$(supabase status -o env 2>/dev/null | grep '^ANON_KEY=' | cut -d= -f2- | tr -d '"')"
  TOKEN=$(curl -s -X POST "$SUPABASE_URL/functions/v1/login" \
    -H "apikey: $ANON" -H "Content-Type: application/json" \
    -d '{"email":"owner@demo.kabo.test","password":"demopass123"}' \
    | python3 -c 'import sys,json; print(json.load(sys.stdin)["data"]["session"]["access_token"])' 2>/dev/null || echo none)

  HTML=$(curl -s -X POST "$SUPABASE_URL/functions/v1/receipt-render" \
    -H "Authorization: Bearer $TOKEN" -H "Content-Type: application/json" \
    -d "{\"receipt_id\":\"$RECEIPT1_ID\",\"format\":\"html\"}")
  check "render: html contains shop name" "yes" "$(echo "$HTML" | grep -q "Mama Njeri" && echo yes || echo no)"

  ESC=$(curl -s -X POST "$SUPABASE_URL/functions/v1/receipt-render" \
    -H "Authorization: Bearer $TOKEN" -H "Content-Type: application/json" \
    -d "{\"receipt_id\":\"$RECEIPT1_ID\",\"format\":\"escpos\"}")
  check "render: escpos returns bytes" "ok" "$(echo "$ESC" | python3 -c 'import sys,json; d=json.load(sys.stdin); print("ok" if d["ok"] and d["data"]["bytes_length"]>0 else "bad")' 2>/dev/null || echo bad)"

  PDF_CODE=$(curl -s -o /dev/null -w "%{http_code}" -X POST "$SUPABASE_URL/functions/v1/receipt-render" \
    -H "Authorization: Bearer $TOKEN" -H "Content-Type: application/json" \
    -d "{\"receipt_id\":\"$RECEIPT1_ID\",\"format\":\"pdf\"}")
  check "render: pdf is a clear 501" "501" "$PDF_CODE"
else
  echo "SKIP  render checks (functions not serving on $SUPABASE_URL)"
fi

echo
echo "== Result: $PASS passed, $FAIL failed =="
[ "$FAIL" -eq 0 ]
