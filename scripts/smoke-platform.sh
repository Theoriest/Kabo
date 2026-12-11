#!/usr/bin/env bash
# Kabo platform smoke test.
#
# Verifies the storage layout: buckets exist, shop-scoped storage RLS
# isolates files, logos are publicly readable.
# Run:  supabase db reset && ./scripts/smoke-platform.sh
set -u

DB_HOST="${DB_HOST:-127.0.0.1}"
DB_PORT="${DB_PORT:-54322}"
export PGPASSWORD="${PGPASSWORD:-postgres}"
PSQL=(psql -h "$DB_HOST" -p "$DB_PORT" -U postgres -d postgres -v ON_ERROR_STOP=1 -qAt)

SHOP='33333333-3333-3333-3333-333333333333'
OWNER='11111111-1111-1111-1111-111111111111'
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

as_user() {
  local claims="$1" sql="$2"
  "${PSQL[@]}" <<SQL
begin;
set local role authenticated;
set local request.jwt.claims = '$claims';
$sql
commit;
SQL
}

echo "== Kabo platform smoke test =="

check "both buckets exist" "2" "$("${PSQL[@]}" -c "select count(*) from storage.buckets where id in ('kabo-receipts','kabo-logos');")"
check "storage policies are in place" "6" "$("${PSQL[@]}" -c "select count(*) from pg_policies where schemaname='storage' and policyname like 'kabo_%';")"

# fixture files (written by the app/backend normally)
"${PSQL[@]}" >/dev/null -c "insert into storage.objects (bucket_id, name) values ('kabo-receipts', '$SHOP/test-receipt.pdf');"
"${PSQL[@]}" >/dev/null -c "insert into storage.objects (bucket_id, name) values ('kabo-logos', '$SHOP/logo.png');"

OWNER_SEES=$(as_user "{\"sub\":\"$OWNER\",\"role\":\"authenticated\",\"app_role\":\"owner\"}" "select count(*) from storage.objects where bucket_id='kabo-receipts';")
check "shop members see their files" "1" "$OWNER_SEES"

OUTSIDER_SEES=$(as_user "{\"sub\":\"$OUTSIDER\",\"role\":\"authenticated\",\"app_role\":\"owner\"}" "select count(*) from storage.objects where bucket_id='kabo-receipts';")
check "outsiders see none of the files" "0" "$OUTSIDER_SEES"

LOGO_PUBLIC=$("${PSQL[@]}" <<SQL
begin;
set local role anon;
select count(*) from storage.objects where bucket_id='kabo-logos';
commit;
SQL
)
check "logos are publicly readable" "1" "$LOGO_PUBLIC"

echo
echo "== Result: $PASS passed, $FAIL failed =="
[ "$FAIL" -eq 0 ]
