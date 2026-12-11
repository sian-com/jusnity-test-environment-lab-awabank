#!/usr/bin/env bash
# main（脆弱性のある構成）で、4つの構造上の問題がそのまま再現することを確かめる。
# 期待どおりでない応答が1件でもあるか、途中のコマンド（psql など）が失敗すれば、終了コード 1 で止まる。
set -Eeuo pipefail
trap 'echo "FAIL: unexpected command failure at line ${LINENO}" >&2; exit 1' ERR

cd "$(dirname "$0")/.."
PORT="${LAB_PORT:-21020}"
SANDBOX_PORT="${LAB_SANDBOX_PORT:-21021}"
BASE_URL="http://127.0.0.1:${PORT}"
SANDBOX_DIRECT_URL="http://127.0.0.1:${SANDBOX_PORT}"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

# login <url> <login_id> <password> <outfile> -> HTTP ステータスを標準出力へ（接続できなければ 000）
login() {
  python3 -c 'import json,sys; print(json.dumps({"login_id": sys.argv[1], "password": sys.argv[2]}))' "$2" "$3" > "$TMP_DIR/login_body.json"
  curl -sS -o "$4" -w '%{http_code}' -m 5 -H 'Content-Type: application/json' \
    --data-binary @"$TMP_DIR/login_body.json" "$1" 2>/dev/null || true
}

json_field() {
  python3 -c 'import json,sys; d=json.load(open(sys.argv[1], encoding="utf-8")); v=d.get(sys.argv[2]); sys.exit(1) if not isinstance(v, str) or not v else print(v)' "$1" "$2"
}

audit_count() {
  local n
  n="$(docker compose exec -T db psql -U postgres -d lab_oa -t -A -c "SELECT count(*) FROM portal.auth_events;")"
  [[ "$n" =~ ^[0-9]+$ ]] || fail "could not read portal.auth_events count (got '${n}')"
  echo "$n"
}

echo "=== [0] Waiting for service readiness (${BASE_URL}/ready) ==="
ready_ok=0
for _ in $(seq 1 40); do
  resp="$(curl -fsS -m 2 "${BASE_URL}/ready" 2>/dev/null || true)"
  if echo "$resp" | python3 -c 'import sys,json; d=json.load(sys.stdin); sys.exit(0 if d.get("service")=="jusnity-oa-lab" and d.get("component")=="portal" and d.get("notices_seeded")==3 else 1)' 2>/dev/null; then
    ready_ok=1
    break
  fi
  sleep 1
done
[[ "$ready_ok" -eq 1 ]] || fail "jusnity-oa-lab portal did not become ready on ${BASE_URL}"

echo "=== [1] Layer 1: the retired-by-plan sandbox is still running and reachable from the entry point ==="
for url in "${BASE_URL}/sandbox/ready" "${SANDBOX_DIRECT_URL}/sandbox/ready"; do
  code="$(curl -sS -o "$TMP_DIR/sb_ready.json" -w '%{http_code}' -m 5 "$url" 2>/dev/null || true)"
  [[ "$code" == "200" ]] || fail "expected sandbox to answer 200 at ${url}, got ${code}"
  python3 - "$TMP_DIR/sb_ready.json" "$url" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
if not (d.get("service") == "jusnity-oa-lab" and d.get("component") == "sandbox" and d.get("records_seeded") == 6):
    sys.exit(f"FAIL: unexpected sandbox ready body at {sys.argv[2]}: {d}")
PY
done

code="$(login "${BASE_URL}/api/login" lab_staff_01 Staff01-demo-pass "$TMP_DIR/staff_login.json")"
[[ "$code" == "200" ]] || fail "expected staff login to succeed, got ${code}"
staff_token="$(json_field "$TMP_DIR/staff_login.json" token)" || fail "staff login returned no token"
code="$(curl -sS -o "$TMP_DIR/envs.json" -w '%{http_code}' -m 5 -H "Authorization: Bearer ${staff_token}" "${BASE_URL}/api/environments" || true)"
[[ "$code" == "200" ]] || fail "expected /api/environments 200, got ${code}"
python3 - "$TMP_DIR/envs.json" <<'PY'
import datetime, json, sys
items = json.load(open(sys.argv[1], encoding="utf-8")).get("items", [])
sb = [x for x in items if x.get("env_code") == "oa-sandbox"]
if len(sb) != 1:
    sys.exit(f"FAIL: oa-sandbox not found in inventory: {items}")
sb = sb[0]
if sb.get("status") != "active" or sb.get("retire_on") != "2021-09-30":
    sys.exit(f"FAIL: expected oa-sandbox active with retire_on 2021-09-30, got {sb}")
if datetime.date.fromisoformat(sb["retire_on"]) >= datetime.date.today():
    sys.exit("FAIL: retire_on is not in the past")
print(f"REPRODUCED Layer 1: sandbox answers via gateway /sandbox/ and direct port; inventory says retire_on={sb['retire_on']} but status={sb['status']}.")
PY

echo "=== [2] Layer 3: leftover / disabled / expired accounts still log in with ID and password only ==="
pre_audit="$(audit_count)"
code="$(login "${BASE_URL}/sandbox/api/login" lab_test_shared test1234 "$TMP_DIR/sb_login.json")"
[[ "$code" == "200" ]] || fail "expected shared test account to log in to sandbox, got ${code}"
shared_token="$(json_field "$TMP_DIR/sb_login.json" token)" || fail "sandbox login returned no token"
for spec in "lab_test_shared:test1234" "lab_test_shared_b:test5678" "lab_vendor_old:Vendor-2021-pass" "lab_contract_2021:Contract-2021-pass"; do
  lid="${spec%%:*}"
  pw="${spec#*:}"
  code="$(login "${BASE_URL}/api/login" "$lid" "$pw" "$TMP_DIR/acc_login.json")"
  [[ "$code" == "200" ]] || fail "expected ${lid} to log in to portal on vulnerable main, got ${code}"
  json_field "$TMP_DIR/acc_login.json" token > /dev/null || fail "${lid} login returned no token"
done
wrong_pw="wrong-$(python3 -c 'import secrets; print(secrets.token_hex(6))')"
code="$(login "${BASE_URL}/api/login" lab_staff_01 "$wrong_pw" "$TMP_DIR/bad_login.json")"
[[ "$code" == "401" ]] || fail "expected wrong password to be rejected with 401, got ${code}"
echo "REPRODUCED Layer 3: lab_test_shared and lab_test_shared_b (shared test IDs), lab_vendor_old (disabled_at set) and lab_contract_2021 (valid_until passed) all received tokens."

echo "=== [3] Layer 2: customer data left in the sandbox is readable (list API and AI-work export) ==="
code="$(curl -sS -o "$TMP_DIR/customers.json" -w '%{http_code}' -m 5 -H "Authorization: Bearer ${shared_token}" "${BASE_URL}/sandbox/api/customers" || true)"
[[ "$code" == "200" ]] || fail "expected sandbox customers 200, got ${code}"
code="$(curl -sS -o "$TMP_DIR/export.jsonl" -w '%{http_code}' -m 5 -H "Authorization: Bearer ${shared_token}" "${BASE_URL}/sandbox/api/ai-workbench/export" || true)"
[[ "$code" == "200" ]] || fail "expected AI-work export 200, got ${code}"
python3 - "$TMP_DIR/customers.json" "$TMP_DIR/export.jsonl" <<'PY'
import json, sys
cust = json.load(open(sys.argv[1], encoding="utf-8"))
items = cust.get("items", [])
if cust.get("count") != 6 or len(items) != 6:
    sys.exit(f"FAIL: expected 6 leftover customer records, got {cust.get('count')}")
names = {x.get("holder_name") for x in items}
if not {"山田 太郎", "サンプル商事株式会社"} <= names:
    sys.exit(f"FAIL: expected fictional customer names, got {names}")
if not any(x.get("payout_account_no") == "PAYOUT-SAMPLE-0001" for x in items):
    sys.exit("FAIL: expected payout account number in leftover data")
lines = [json.loads(l) for l in open(sys.argv[2], encoding="utf-8") if l.strip()]
docs = [l for l in lines if l.get("kind") == "doc"]
recs = [l for l in lines if l.get("kind") == "record"]
if len(docs) != 2 or len(recs) != 6 or "東京都サンプル区見本町" not in docs[0].get("body", ""):
    sys.exit(f"FAIL: unexpected AI-work export shape docs={len(docs)} records={len(recs)}")
print(f"REPRODUCED Layer 2: {len(items)} leftover customer records and {len(docs)} AI-work documents with pasted customer data were returned.")
PY

echo "=== [4] Layer 4: none of the login attempts above were recorded ==="
post_audit="$(audit_count)"
[[ "$post_audit" == "$pre_audit" ]] || fail "expected no new rows in portal.auth_events on vulnerable main (pre=${pre_audit}, post=${post_audit})"
echo "REPRODUCED Layer 4: 6 login attempts after the baseline (5 succeeded, 1 failed) left 0 rows in portal.auth_events."

echo "ALL VULNERABILITY REPRODUCTION CHECKS PASSED"
