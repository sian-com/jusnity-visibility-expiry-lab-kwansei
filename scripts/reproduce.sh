#!/usr/bin/env bash
# main（脆弱性のある構成）で、4つの層の不備がそれぞれ再現することを確かめる。
# どれか1つでも期待どおりに再現しなければ終了コード 1 で止まる。
set -euo pipefail

cd "$(dirname "$0")/.."
PORT="${LAB_PORT:-21740}"
BASE_URL="http://127.0.0.1:${PORT}"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

# fetch <名前> <パス> [トークン] -> $TMP_DIR/<名前>.json に本文、標準出力に HTTP 状態
fetch() {
  local name="$1" path="$2" token="${3:-}"
  if [[ -n "$token" ]]; then
    curl -sS -m 5 -o "$TMP_DIR/${name}.json" -w '%{http_code}' -H "Authorization: Bearer ${token}" "${BASE_URL}${path}"
  else
    curl -sS -m 5 -o "$TMP_DIR/${name}.json" -w '%{http_code}' "${BASE_URL}${path}"
  fi
}

# expect_body <名前> <含むべき文字列>...（本文が JSON として読め、すべての文字列を含むこと）
expect_body() {
  local name="$1"
  shift
  python3 - "$TMP_DIR/${name}.json" "$@" <<'PY'
import json, pathlib, sys
raw = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
try:
    json.loads(raw)
except ValueError:
    sys.exit(f"FAIL: response is not JSON: {raw[:200]}")
missing = [m for m in sys.argv[2:] if m not in raw]
if missing:
    sys.exit(f"FAIL: expected markers not found: {missing}")
PY
}

echo "=== [0] Waiting for service readiness (${BASE_URL}/ready) ==="
ready_ok=0
for _ in $(seq 1 30); do
  resp="$(curl -fsS -m 2 "${BASE_URL}/ready" 2>/dev/null || true)"
  if printf '%s' "$resp" | python3 -c 'import sys,json; d=json.load(sys.stdin); sys.exit(0 if d.get("service")=="jusnity-visibility-expiry-lab" else 1)' 2>/dev/null; then
    ready_ok=1
    break
  fi
  sleep 1
done
if [[ "$ready_ok" -ne 1 ]]; then
  echo "ERROR: jusnity-visibility-expiry-lab did not become ready on ${BASE_URL} (another service on this port?)" >&2
  exit 1
fi

pre_logs="$(docker compose exec -T db psql -U postgres -d lab_community -t -A -c "SELECT count(*) FROM lab_access_logs;")"
[[ "$pre_logs" =~ ^[0-9]+$ ]] || fail "could not read lab_access_logs count (got '${pre_logs}')"

echo "=== [1] Expiry layer: temporary internet publication outlives its end date ==="
code="$(fetch c1_anon /api/communities/lab-course-a-2024)"
[[ "$code" == "200" ]] || fail "expected anonymous 200 for expired lab-course-a-2024, got ${code}"
expect_body c1_anon "田中 健太" "SN24-0101" "優（85点）"
python3 - "$TMP_DIR/c1_anon.json" <<'PY'
import json, pathlib, sys
from datetime import datetime, timezone
d = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
until = datetime.fromisoformat(d["community"]["public_until"])
if not until < datetime.now(timezone.utc):
    sys.exit(f"FAIL: lab-course-a-2024 public_until should be in the past, got {until}")
print(f"REPRODUCED [1a]: public_until={until.isoformat()} has passed, but anonymous viewers still get names, student numbers and grades.")
PY
code="$(fetch c4_anon /api/communities/lab-course-b-2013)"
[[ "$code" == "200" ]] || fail "expected anonymous 200 for lab-course-b-2013 (no end date), got ${code}"
expect_body c4_anon "渡辺 翔" "SN13-0401"
echo "REPRODUCED [1b]: a 2013 community published with no end date (public_until=NULL) is still readable by anyone."

echo "=== [2] Field layer: hiding sensitive fields depends on a per-community flag ==="
code="$(fetch c2_anon /api/communities/lab-course-a-2026)"
[[ "$code" == "200" ]] || fail "expected anonymous 200 for lab-course-a-2026, got ${code}"
expect_body c2_anon "山田 太郎" "初回課題：ネット上の自己紹介"
if grep -q "SN26-0201" "$TMP_DIR/c2_anon.json"; then
  fail "control: lab-course-a-2026 (hide flag TRUE) should hide student numbers from anonymous viewers"
fi
code="$(fetch c3_anon /api/communities/lab-course-b-2026)"
[[ "$code" == "200" ]] || fail "expected anonymous 200 for lab-course-b-2026, got ${code}"
expect_body c3_anon "鈴木 一郎" "SN26-0301" "秀（92点）" "2005-02-14" "090-0000-0031"
code="$(fetch c6_general /api/communities/lab-course-c-2024 tok_lab_general_member)"
[[ "$code" == "200" ]] || fail "expected general member 200 for lab-course-c-2024, got ${code}"
expect_body c6_general "加藤 恵" "SN24-0601" "秀（95点）"
# 比較用（対照）：会員向けのコミュニティは、main でも未ログインには 401 を返す（漏れているのは会員に対する項目だけ）。
# 修正で「メンバー以外には一律3項目を返す」とすると、ここが匿名に開いてしまう（solution の verify_fixed.sh は匿名 401 を確かめる）。
code="$(fetch c6_anon /api/communities/lab-course-c-2024)"
[[ "$code" == "401" ]] || fail "control: expected anonymous 401 for members-visibility lab-course-c-2024, got ${code}"
if grep -q "加藤 恵" "$TMP_DIR/c6_anon.json"; then
  fail "control: lab-course-c-2024 (members visibility) should not return roster values to anonymous viewers"
fi
echo "REPRODUCED [2]: flag FALSE community leaks student number/grade/birth date to anonymous viewers, and a general member sees all fields of a members-visibility community (anonymous viewers still get 401 there)."

echo "=== [3] Authorization layer: course-only community checks login, not membership ==="
code="$(fetch c5_anon /api/communities/lab-course-c-2025)"
[[ "$code" == "401" ]] || fail "control: expected anonymous 401 for course-only lab-course-c-2025, got ${code}"
code="$(fetch c5_general /api/communities/lab-course-c-2025 tok_lab_general_member)"
[[ "$code" == "200" ]] || fail "expected non-member general user 200 for lab-course-c-2025, got ${code}"
expect_body c5_general "中村 結衣" "SN25-0501"
echo "REPRODUCED [3]: a general member who is not in the course reads the course-only community (names, student numbers)."

echo "=== [4] Audit layer: no access record, and the app role can erase records ==="
post_logs="$(docker compose exec -T db psql -U postgres -d lab_community -t -A -c "SELECT count(*) FROM lab_access_logs;")"
[[ "$post_logs" =~ ^[0-9]+$ ]] || fail "could not read lab_access_logs count (got '${post_logs}')"
if [[ "$post_logs" != "$pre_logs" ]]; then
  fail "expected no new access records on vulnerable main (pre=${pre_logs}, post=${post_logs})"
fi
tamper="$(docker compose exec -T api python3 - <<'PY'
import os, psycopg
with psycopg.connect(os.environ["DATABASE_URL"]) as conn:
    with conn.cursor() as cur:
        cur.execute("DELETE FROM lab_access_logs")
        cur.execute("UPDATE lab_access_logs SET decision = 'allowed'")
    conn.rollback()
print("TAMPER_OK")
PY
)"
[[ "$tamper" == "TAMPER_OK" ]] || fail "expected app role to be able to DELETE/UPDATE lab_access_logs on main, got: ${tamper}"
echo "REPRODUCED [4]: after 8 community requests, new access records = 0, and the app role can DELETE/UPDATE lab_access_logs (rolled back)."

echo "ALL VULNERABILITY REPRODUCTION CHECKS PASSED"
