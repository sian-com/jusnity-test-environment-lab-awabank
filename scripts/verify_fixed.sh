#!/usr/bin/env bash
# solution（多層修正済み）で、4つの層の修正を別々に確かめる。
# どれか1層の修正を戻すと、起動に失敗する場合も含めて終了コード 1 になる。正常系（本番役ポータルの利用）も確かめる。
# 途中のコマンド（psql・docker compose exec など）が失敗したときも、終了コード 1 にそろえる。
set -Eeuo pipefail
trap 'echo "FAIL: unexpected command failure at line ${LINENO}" >&2; exit 1' ERR

cd "$(dirname "$0")/.."
PORT="${LAB_PORT:-21020}"
SANDBOX_PORT="${LAB_SANDBOX_PORT:-21021}"
BASE_URL="http://127.0.0.1:${PORT}"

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

psql_one() {
  docker compose exec -T db psql -U postgres -d lab_oa -v ON_ERROR_STOP=1 -t -A -c "$1"
}

# 架空顧客データの目印（どの応答・どのDBにも出てはいけない）
MARKERS_FILE="$TMP_DIR/markers.txt"
cat > "$MARKERS_FILE" <<'EOF'
山田 太郎
佐藤 花子
鈴木 一郎
伊藤 美咲
サンプル商事
見本工業
東京都サンプル区見本町
東京都サンプル区架空台
090-0000-0011
090-0000-0012
090-0000-0013
090-0000-0014
SH-0000123
SH-0000456
PAYOUT-SAMPLE-0001
contact@sample-shoji.example.invalid
desk@mihon-kogyo.example.invalid
ichiro.suzuki@example.invalid
EOF

check_no_markers() { # <file> <label>
  python3 - "$MARKERS_FILE" "$1" "$2" <<'PY'
import pathlib, sys
markers = [m for m in pathlib.Path(sys.argv[1]).read_text(encoding="utf-8").splitlines() if m.strip()]
body = pathlib.Path(sys.argv[2]).read_text(encoding="utf-8", errors="replace")
hit = [m for m in markers if m in body]
if hit:
    sys.exit(f"FAIL: customer data markers found in {sys.argv[3]}: {hit[:5]}")
PY
}

echo "=== [0] Waiting for service readiness (${BASE_URL}/ready) ==="
ready_ok=0
for _ in $(seq 1 40); do
  resp="$(curl -fsS -m 2 "${BASE_URL}/ready" 2>/dev/null || true)"
  if echo "$resp" | python3 -c 'import sys,json; d=json.load(sys.stdin); sys.exit(0 if d.get("service")=="jusnity-oa-lab" and d.get("component")=="portal" and d.get("variant")=="hardened-solution" and d.get("notices_seeded")==3 else 1)' 2>/dev/null; then
    ready_ok=1
    break
  fi
  sleep 1
done
[[ "$ready_ok" -eq 1 ]] || fail "jusnity-oa-lab portal (hardened-solution) did not become ready on ${BASE_URL}"

start_max_id="$(psql_one "SELECT coalesce(max(event_id), 0) FROM portal.auth_events;")"
[[ "$start_max_id" =~ ^[0-9]+$ ]] || fail "could not read portal.auth_events (got '${start_max_id}')"

echo "=== [1] Layer 1: the sandbox is retired (no service, no host port, no gateway route, no DB role, inventory updated) ==="
services="$(docker compose config --services | sort | tr '\n' ' ')"
[[ "$services" == "db gateway portal " ]] || fail "expected compose services 'db gateway portal', got '${services}'"

cids="$(docker compose ps -q)"
[[ -n "$cids" ]] || fail "no running containers in this compose project"
# shellcheck disable=SC2086
docker inspect -f '{{index .Config.Labels "com.docker.compose.service"}}|{{json .NetworkSettings.Ports}}' $cids > "$TMP_DIR/ports.txt"
python3 - "$TMP_DIR/ports.txt" "$PORT" <<'PY'
import json, sys
port = sys.argv[2]
seen = {}
for line in open(sys.argv[1], encoding="utf-8"):
    svc, _, ports = line.strip().partition("|")
    seen[svc] = json.loads(ports) if ports and ports != "null" else {}
if set(seen) != {"db", "portal", "gateway"}:
    sys.exit(f"FAIL: expected running services db/portal/gateway, got {sorted(seen)}")
for svc, ports in seen.items():
    published = {k: v for k, v in ports.items() if v}
    if svc == "gateway":
        b = published.get("8080/tcp") or []
        if set(published) != {"8080/tcp"} or len(b) != 1 or b[0].get("HostIp") != "127.0.0.1" or b[0].get("HostPort") != port:
            sys.exit(f"FAIL: gateway must publish only 127.0.0.1:{port}->8080, got {published}")
    elif published:
        sys.exit(f"FAIL: {svc} publishes host ports: {published}")
print(f"PASS [1a]: only gateway publishes 127.0.0.1:{port}; db/portal publish nothing.")
PY

# solution の設計：db は internal: true のネットワークだけにつなぐ（外部へ出る経路から切り離す）
db_cid=""
for cid in $cids; do
  if [[ "$(docker inspect -f '{{index .Config.Labels "com.docker.compose.service"}}' "$cid")" == "db" ]]; then db_cid="$cid"; fi
done
[[ -n "$db_cid" ]] || fail "db container is not running"
db_nets="$(docker inspect -f '{{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}' "$db_cid")"
[[ -n "${db_nets// /}" ]] || fail "db container is attached to no network"
for net in $db_nets; do
  internal="$(docker network inspect -f '{{.Internal}}' "$net")"
  [[ "$internal" == "true" ]] || fail "db is attached to non-internal network ${net} (solution keeps db on internal networks only)"
done
echo "PASS [1b]: db is attached only to internal networks (${db_nets% })."

# 旧直通ポート：接続できない（拒否・タイムアウト）か、待ち受けているのがこのラボの検証環境でなければよい
direct_rc=0
curl -sS -o "$TMP_DIR/direct.txt" -m 3 "http://127.0.0.1:${SANDBOX_PORT}/sandbox/ready" 2>/dev/null || direct_rc=$?
if [[ "$direct_rc" -eq 0 ]]; then
  if grep -q 'jusnity-oa-lab' "$TMP_DIR/direct.txt"; then fail "former sandbox port ${SANDBOX_PORT} still serves this lab"; fi
  check_no_markers "$TMP_DIR/direct.txt" "former sandbox port ${SANDBOX_PORT}"
fi

for path in "/sandbox/ready" "/sandbox/api/customers" "/sandbox/api/ai-workbench/export" "/sandbox/" "//sandbox/ready" "/%73andbox/ready" "/sandbox"; do
  code="$(curl -sS -o "$TMP_DIR/sb_get.txt" -w '%{http_code}' -m 5 -H "Authorization: Bearer probe-$RANDOM" "${BASE_URL}${path}" 2>/dev/null || true)"
  [[ "$code" == "404" ]] || fail "expected 404 for GET ${path} via gateway, got ${code}"
  check_no_markers "$TMP_DIR/sb_get.txt" "GET ${path}"
  if grep -q '"component"' "$TMP_DIR/sb_get.txt"; then fail "GET ${path} returned a component ready body"; fi
done
for spec in "lab_test_shared:test1234" "lab_staff_01:Staff01-demo-pass"; do
  code="$(login "${BASE_URL}/sandbox/api/login" "${spec%%:*}" "${spec#*:}" "$TMP_DIR/sb_login.txt")"
  [[ "$code" == "404" ]] || fail "expected 404 for POST /sandbox/api/login as ${spec%%:*}, got ${code}"
  if grep -q '"token"' "$TMP_DIR/sb_login.txt"; then fail "sandbox login issued a token for ${spec%%:*}"; fi
done

sandbox_role="$(psql_one "SELECT count(*) FROM pg_roles WHERE rolname = 'sandbox_app';")"
[[ "$sandbox_role" == "0" ]] || fail "sandbox_app DB role still exists"

code="$(login "${BASE_URL}/api/login" lab_staff_01 Staff01-demo-pass "$TMP_DIR/staff_login.json")"
[[ "$code" == "200" ]] || fail "expected staff login to succeed (positive control), got ${code}"
staff_token="$(json_field "$TMP_DIR/staff_login.json" token)" || fail "staff login returned no token"
code="$(curl -sS -o "$TMP_DIR/envs.json" -w '%{http_code}' -m 5 -H "Authorization: Bearer ${staff_token}" "${BASE_URL}/api/environments" || true)"
[[ "$code" == "200" ]] || fail "expected /api/environments 200, got ${code}"
python3 - "$TMP_DIR/envs.json" <<'PY'
import datetime, json, sys
items = json.load(open(sys.argv[1], encoding="utf-8")).get("items", [])
by = {x.get("env_code"): x for x in items}
if set(by) != {"oa-portal", "oa-sandbox"}:
    sys.exit(f"FAIL: unexpected inventory {sorted(by)}")
sb = by["oa-sandbox"]
if sb.get("status") != "retired" or not sb.get("retired_at"):
    sys.exit(f"FAIL: oa-sandbox must be retired with retired_at, got {sb}")
today = datetime.date.today()
overdue = [x["env_code"] for x in items if x.get("status") == "active" and x.get("retire_on") and datetime.date.fromisoformat(x["retire_on"]) < today]
if overdue:
    sys.exit(f"FAIL: active environments past retire_on: {overdue}")
if by["oa-portal"].get("status") != "active":
    sys.exit("FAIL: oa-portal must stay active")
PY
echo "PASS [1]: sandbox service/port/route/DB role removed (7 GET forms + 2 logins -> 404, port ${SANDBOX_PORT} does not serve the lab, curl rc=${direct_rc}) and inventory marks oa-sandbox retired."

echo "=== [2] Layer 2: no leftover customer data anywhere in the database cluster ==="
docker compose exec -T db pg_dumpall -U postgres --data-only > "$TMP_DIR/dumpall.sql" || fail "pg_dumpall failed"
grep -qF "全社掲示：年末年始の窓口体制" "$TMP_DIR/dumpall.sql" || fail "positive control: portal notice not found in dump (dump is empty or broken)"
check_no_markers "$TMP_DIR/dumpall.sql" "pg_dumpall --data-only"
sandbox_schema="$(psql_one "SELECT count(*) FROM information_schema.schemata WHERE schema_name = 'sandbox';")"
[[ "$sandbox_schema" == "0" ]] || fail "sandbox schema still exists"
notices="$(psql_one "SELECT count(*) FROM portal.notices;")"
[[ "$notices" == "3" ]] || fail "portal.notices must keep its 3 rows, got ${notices}"
echo "PASS [2]: pg_dumpall has 0 of $(grep -c . "$MARKERS_FILE") customer markers, sandbox schema is gone, portal notices kept (3 rows)."

echo "=== [3] Layer 3: shared-test / disabled / expired / wrong / unknown accounts are rejected; staff still work ==="
wrong_pw="wrong-$(python3 -c 'import secrets; print(secrets.token_hex(6))')"
unknown_id="lab_unknown_$(python3 -c 'import secrets; print(secrets.token_hex(4))')"
for spec in "lab_test_shared|test1234" "lab_test_shared_b|test5678" "lab_vendor_old|Vendor-2021-pass" "lab_contract_2021|Contract-2021-pass" "lab_staff_01|${wrong_pw}" "${unknown_id}|Staff01-demo-pass"; do
  lid="${spec%%|*}"
  pw="${spec#*|}"
  code="$(login "${BASE_URL}/api/login" "$lid" "$pw" "$TMP_DIR/deny.json")"
  [[ "$code" == "401" ]] || fail "expected 401 for login as ${lid}, got ${code}"
  python3 - "$TMP_DIR/deny.json" "$lid" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
if d != {"detail": "invalid_credentials"}:
    sys.exit(f"FAIL: unexpected 401 body for {sys.argv[2]}: {d}")
PY
done

code="$(login "${BASE_URL}/api/login" lab_staff_01 Staff01-demo-pass "$TMP_DIR/ok1.json")"
[[ "$code" == "200" ]] || fail "expected lab_staff_01 login 200, got ${code}"
token1="$(json_field "$TMP_DIR/ok1.json" token)" || fail "lab_staff_01 login returned no token"
code="$(login "${BASE_URL}/api/login" lab_staff_02 Staff02-demo-pass "$TMP_DIR/ok2.json")"
[[ "$code" == "200" ]] || fail "expected lab_staff_02 login 200, got ${code}"
token2="$(json_field "$TMP_DIR/ok2.json" token)" || fail "lab_staff_02 login returned no token"

code="$(curl -sS -o "$TMP_DIR/notices.json" -w '%{http_code}' -m 5 -H "Authorization: Bearer ${token1}" "${BASE_URL}/api/notices" || true)"
[[ "$code" == "200" ]] || fail "expected /api/notices 200 for staff, got ${code}"
python3 - "$TMP_DIR/notices.json" <<'PY'
import json, sys
items = json.load(open(sys.argv[1], encoding="utf-8")).get("items", [])
if len(items) != 3 or items[0].get("title") != "全社掲示：年末年始の窓口体制":
    sys.exit(f"FAIL: unexpected notices {items}")
PY
for hdr in "" "Authorization: Bearer invalid-$RANDOM"; do
  if [[ -z "$hdr" ]]; then
    code="$(curl -sS -o /dev/null -w '%{http_code}' -m 5 "${BASE_URL}/api/notices" || true)"
  else
    code="$(curl -sS -o /dev/null -w '%{http_code}' -m 5 -H "$hdr" "${BASE_URL}/api/notices" || true)"
  fi
  [[ "$code" == "401" ]] || fail "expected 401 for /api/notices without valid token, got ${code}"
done
echo "PASS [3]: 6 bad logins (2 shared test IDs, disabled, expired, wrong password, unknown ID) -> identical 401, 2 staff logins -> 200, notices need a valid token."

echo "=== [4] Layer 4: every login attempt in this run is recorded 1-to-1 without secrets; app role cannot read or tamper ==="
psql_one "SELECT coalesce(json_agg(t ORDER BY t.event_id)::text, '[]') FROM (SELECT event_id, component, login_id, outcome, reason, source_ip FROM portal.auth_events WHERE event_id > ${start_max_id}) t;" > "$TMP_DIR/audit.json"
python3 - "$TMP_DIR/audit.json" "$unknown_id" "$wrong_pw" "$staff_token" "$token1" "$token2" <<'PY'
import json, pathlib, sys
raw = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
unknown_id, wrong_pw = sys.argv[2], sys.argv[3]
tokens = sys.argv[4:7]
rows = json.loads(raw)
# 理由コードは直し方によって違ってよい（DB で無効化しても、アプリで種類を見て拒否してもよい）。結果と login_id で照らす。
expected = [
    ("lab_staff_01", "success"),
    ("lab_test_shared", "failure"),
    ("lab_test_shared_b", "failure"),
    ("lab_vendor_old", "failure"),
    ("lab_contract_2021", "failure"),
    ("lab_staff_01", "failure"),
    (unknown_id, "failure"),
    ("lab_staff_01", "success"),
    ("lab_staff_02", "success"),
]
actual = [(r["login_id"], r["outcome"]) for r in rows]
if actual != expected:
    sys.exit(f"FAIL: audit rows mismatch\nexpected ({len(expected)}): {expected}\nactual   ({len(actual)}): {actual}")
if any(not r.get("component") or not r.get("reason") for r in rows):
    sys.exit("FAIL: component or reason missing in audit rows")
if any(not r.get("source_ip") for r in rows):
    sys.exit("FAIL: source_ip missing in audit rows")
for secret in ["test1234", "test5678", "Vendor-2021-pass", "Contract-2021-pass", "Staff01-demo-pass", "Staff02-demo-pass", wrong_pw, *tokens]:
    if secret and secret in raw:
        sys.exit("FAIL: a password or token leaked into portal.auth_events")
print(f"PASS [4a]: {len(actual)} login attempts matched 1-to-1 in portal.auth_events with no password or token.")
PY

docker compose exec -T portal python3 - <<'PY'
import os, sys
import psycopg

checks = [
    ("select_audit", "SELECT * FROM portal.auth_events LIMIT 1"),
    ("update_audit", "UPDATE portal.auth_events SET outcome = 'success'"),
    ("delete_audit", "DELETE FROM portal.auth_events"),
    ("reenable_account", "UPDATE portal.accounts SET disabled_at = NULL WHERE login_id = 'lab_test_shared'"),
    ("read_password_hash", "SELECT password_hash FROM portal.accounts LIMIT 1"),
]
with psycopg.connect(os.environ["DATABASE_URL"], autocommit=True) as conn:
    for label, sql in checks:
        try:
            with conn.cursor() as cur:
                cur.execute("BEGIN READ WRITE")
                cur.execute(sql)
                cur.execute("ROLLBACK")
            sys.exit(f"FAIL: {label} unexpectedly succeeded as portal_app")
        except psycopg.Error as exc:
            try:
                conn.execute("ROLLBACK")
            except psycopg.Error:
                pass
            if exc.sqlstate != "42501":
                sys.exit(f"FAIL: {label} failed with unexpected sqlstate={exc.sqlstate}")
    # 照合関数は理由コードと成功時の表示名だけを返し、失敗時にアカウントの種類や状態を漏らさない
    probes = [
        ("lab_test_shared_b", "wrong-probe", ("bad_password", None)),
        ("lab_vendor_old", "wrong-probe", ("bad_password", None)),
        ("lab_test_shared_b", "test5678", ("account_kind_not_allowed", None)),
        ("lab_staff_01", "Staff01-demo-pass", ("ok", "架空 職員A")),
    ]
    for lid, pw, want in probes:
        with conn.cursor() as cur:
            cur.execute("SELECT * FROM portal.check_login(%s, %s)", (lid, pw))
            cols = [d.name for d in cur.description]
            rows = cur.fetchall()
        if cols != ["reason", "display_name"] or [tuple(r) for r in rows] != [want]:
            sys.exit(f"FAIL: portal.check_login({lid}) returned columns={cols} rows={rows}; expected only {want}")
print(f"PASS [4b]: portal_app got 42501 for all {len(checks)} read/tamper attempts on audit and account tables, "
      f"and portal.check_login returned only a reason code (plus display name on success) for {len(probes)} probes (solution privilege design).")
PY

echo "ALL FIXED VERIFICATION CHECKS PASSED"
