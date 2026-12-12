#!/usr/bin/env bash
# solution（多層修正済み）で、4つの層の修正をそれぞれ独立に確かめる。
# どの層の修正を1つ戻しても、いずれかの検査が落ちて終了コード 1 になる（その層より前の検査で先に落ちることがある。
# 例：層3のメンバー確認を外すと、同じメンバー判定を使う層1の e_c1_general で落ちる）。正常系（メンバー・期限内の公開）も確かめる。
set -euo pipefail

cd "$(dirname "$0")/.."
PORT="${LAB_PORT:-21740}"
BASE_URL="http://127.0.0.1:${PORT}"

TMP_DIR="$(mktemp -d)"
BOUNDARY_DIRTY=0
cleanup() {
  # 境界の検査（lab-course-a-2026 の public_until を書き換える）の途中で落ちたときは、期限を「20日後」に戻してから終わる。
  # 戻さないと、もう一度流したときに期限切れのまま e_c2_anon で落ち続ける。
  if [[ "$BOUNDARY_DIRTY" -eq 1 ]]; then
    docker compose exec -T db psql -v ON_ERROR_STOP=1 -q -U postgres -d lab_community -t -A \
      -c "UPDATE lab_communities SET public_until = now() + interval '20 days' WHERE community_code = 'lab-course-a-2026';" >/dev/null 2>&1 \
      || echo "WARN: could not restore public_until of lab-course-a-2026; run 'docker compose down -v' before re-running" >&2
  fi
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

# fetch <名前> <パス> [トークン | RAW:<Authorization ヘッダーの値>] -> 本文は $TMP_DIR/<名前>.json、標準出力に HTTP 状態
fetch() {
  local name="$1" path="$2" auth="${3:-}"
  if [[ -z "$auth" ]]; then
    curl -sS -m 5 -D "$TMP_DIR/${name}.hdr" -o "$TMP_DIR/${name}.json" -w '%{http_code}' "${BASE_URL}${path}"
  elif [[ "$auth" == RAW:* ]]; then
    curl -sS -m 5 -D "$TMP_DIR/${name}.hdr" -o "$TMP_DIR/${name}.json" -w '%{http_code}' -H "Authorization: ${auth#RAW:}" "${BASE_URL}${path}"
  else
    curl -sS -m 5 -D "$TMP_DIR/${name}.hdr" -o "$TMP_DIR/${name}.json" -w '%{http_code}' -H "Authorization: Bearer ${auth}" "${BASE_URL}${path}"
  fi
}

# expect <名前> <期待する状態> <パス> [認証]
expect() {
  local name="$1" want="$2" path="$3" auth="${4:-}" got
  got="$(fetch "$name" "$path" "$auth")"
  [[ "$got" == "$want" ]] || fail "${name}: expected HTTP ${want} for ${path}, got ${got}"
}

# check_view <名前> <public|member> <含むべき文字列>... -- <含んではいけない文字列>...
check_view() {
  python3 - "$TMP_DIR" "$@" <<'PY'
import json, pathlib, sys
tmp, name, mode, *rest = sys.argv[1:]
sep = rest.index("--") if "--" in rest else len(rest)
must, must_not = rest[:sep], rest[sep + 1:]
raw = (pathlib.Path(tmp) / f"{name}.json").read_text(encoding="utf-8")
hdr = (pathlib.Path(tmp) / f"{name}.hdr").read_text(encoding="utf-8").lower()
if "cache-control: no-store" not in hdr:
    sys.exit(f"FAIL: {name}: missing Cache-Control: no-store")
d = json.loads(raw)
entries = d.get("entries")
if not isinstance(entries, list) or not entries:
    sys.exit(f"FAIL: {name}: entries missing or empty")
public_keys = {"full_name", "report_title", "comment_body"}
for e in entries:
    if mode == "public" and set(e.keys()) != public_keys:
        sys.exit(f"FAIL: {name}: non-member view returned keys {sorted(e.keys())}, expected {sorted(public_keys)}")
    if mode == "member" and "student_number" not in e:
        sys.exit(f"FAIL: {name}: member view lost student_number")
missing = [m for m in must if m not in raw]
leaked = [m for m in must_not if m in raw]
if missing:
    sys.exit(f"FAIL: {name}: expected markers missing {missing}")
if leaked:
    sys.exit(f"FAIL: {name}: forbidden markers leaked {leaked}")
PY
}

# check_denied <名前> <期待する detail>（本文が {"detail": ...} だけで、名簿の値を含まないこと）
check_denied() {
  python3 - "$TMP_DIR" "$1" "$2" <<'PY'
import json, pathlib, sys
tmp, name, detail = sys.argv[1:]
raw = (pathlib.Path(tmp) / f"{name}.json").read_text(encoding="utf-8")
d = json.loads(raw)
if d != {"detail": detail}:
    sys.exit(f"FAIL: {name}: unexpected denial body {d}")
PY
}

psql_admin() {
  docker compose exec -T db psql -v ON_ERROR_STOP=1 -q -U postgres -d lab_community -t -A -c "$1"
}

echo "=== [0] Waiting for service readiness (${BASE_URL}/ready) ==="
ready_ok=0
for _ in $(seq 1 30); do
  resp="$(curl -fsS -m 2 "${BASE_URL}/ready" 2>/dev/null || true)"
  if printf '%s' "$resp" | python3 -c 'import sys,json; d=json.load(sys.stdin); sys.exit(0 if d.get("service")=="jusnity-visibility-expiry-lab" and d.get("variant")=="hardened-solution" else 1)' 2>/dev/null; then
    ready_ok=1
    break
  fi
  sleep 1
done
if [[ "$ready_ok" -ne 1 ]]; then
  echo "ERROR: jusnity-visibility-expiry-lab (hardened-solution) did not become ready on ${BASE_URL}" >&2
  exit 1
fi

echo "=== [1] Expiry layer: expired / no-end-date publication is denied, members keep access, boundary is evaluated per request ==="
expect e_c1_anon 401 /api/communities/lab-course-a-2024
check_denied e_c1_anon authentication_required
expect e_c4_anon 401 /api/communities/lab-course-b-2013
check_denied e_c4_anon authentication_required
expect e_c1_general 403 /api/communities/lab-course-a-2024 tok_lab_general_member
check_denied e_c1_general forbidden
expect e_c1_student 403 /api/communities/lab-course-a-2024 tok_lab_student_yamada
check_denied e_c1_student forbidden
expect e_c1_instructor 200 /api/communities/lab-course-a-2024 tok_lab_instructor
check_view e_c1_instructor member "田中 健太" "SN24-0101"
expect e_c2_anon 200 /api/communities/lab-course-a-2026
check_view e_c2_anon public "山田 太郎" "初回課題：ネット上の自己紹介"

# 境界：期限を3秒後にする → 期限内は 200 → 期限を過ぎた次のリクエストは 401 → now() に書き換えた直後（期限を過ぎた直後）も 401 → 戻すと 200
BOUNDARY_DIRTY=1
psql_admin "UPDATE lab_communities SET public_until = now() + interval '3 seconds' WHERE community_code = 'lab-course-a-2026';"
expect e_b_before 200 /api/communities/lab-course-a-2026
sleep 4
expect e_b_after 401 /api/communities/lab-course-a-2026
check_denied e_b_after authentication_required
psql_admin "UPDATE lab_communities SET public_until = now() WHERE community_code = 'lab-course-a-2026';"
expect e_b_exact 401 /api/communities/lab-course-a-2026
psql_admin "UPDATE lab_communities SET public_until = NULL WHERE community_code = 'lab-course-a-2026';"
expect e_b_null 401 /api/communities/lab-course-a-2026
psql_admin "UPDATE lab_communities SET public_until = now() + interval '20 days' WHERE community_code = 'lab-course-a-2026';"
BOUNDARY_DIRTY=0
expect e_b_restored 200 /api/communities/lab-course-a-2026
check_view e_b_restored public "山田 太郎"
echo "PASS [1]: expired (2024) and no-end-date (2013) publications denied; instructor still reads; +3s/just-past/NULL boundaries enforced per request."

echo "=== [2] Field layer: non-members get only name/report/comment regardless of the per-community flag ==="
expect f_c3_anon 200 /api/communities/lab-course-b-2026
check_view f_c3_anon public "鈴木 一郎" "成果発表：地域サークルの情報発信" -- "SN26-0301" "秀（92点）" "2005-02-14" "090-0000-0031" "東京都サンプル区" "example.invalid"
expect f_c6_general 200 /api/communities/lab-course-c-2024 tok_lab_general_member
check_view f_c6_general public "加藤 恵" "活動報告：外部評価を受けて" -- "SN24-0601" "秀（95点）" "2004-08-08" "090-0000-0061" "example.invalid"
# 会員向け（members）はログインした会員向け。未ログインに3項目を返す修正は、会員向けの内容をインターネットに出すので不合格。
expect f_c6_anon 401 /api/communities/lab-course-c-2024
check_denied f_c6_anon authentication_required
expect f_c2_general 200 /api/communities/lab-course-a-2026 tok_lab_general_member
check_view f_c2_general public "佐藤 花子" -- "SN26-0201" "SN26-0202" "暫定"
expect f_c3_instructor 200 /api/communities/lab-course-b-2026 tok_lab_instructor
check_view f_c3_instructor member "鈴木 一郎" "SN26-0301" "秀（92点）"
expect f_c2_student 200 /api/communities/lab-course-a-2026 tok_lab_student_yamada
check_view f_c2_student member "山田 太郎" "SN26-0201"
echo "PASS [2]: flag-FALSE internet community and members-visibility community return only 3 public fields to non-members; members-visibility community denies anonymous viewers (401); members still see full records."

echo "=== [3] Authorization layer: course-only community requires membership, not just login ==="
expect a_c5_anon 401 /api/communities/lab-course-c-2025
check_denied a_c5_anon authentication_required
expect a_c5_general 403 /api/communities/lab-course-c-2025 tok_lab_general_member
check_denied a_c5_general forbidden
expect a_c5_badtoken 401 /api/communities/lab-course-c-2025 tok_does_not_exist
check_denied a_c5_badtoken authentication_required
expect a_c5_basic 401 /api/communities/lab-course-c-2025 "RAW:Basic dG9rX2xhYl9pbnN0cnVjdG9yOg=="
check_denied a_c5_basic authentication_required
expect a_c5_emptybearer 401 /api/communities/lab-course-c-2025 "RAW:Bearer "
expect a_c5_student 200 /api/communities/lab-course-c-2025 tok_lab_student_yamada
check_view a_c5_student member "中村 結衣" "SN25-0501"
expect a_c5_instructor 200 /api/communities/lab-course-c-2025 tok_lab_instructor
check_view a_c5_instructor member "小林 大輔"
expect a_missing 404 /api/communities/lab-course-z-1999 tok_lab_general_member
oa_code="$(curl -s -o /dev/null -w '%{http_code}' -m 3 "${BASE_URL}/openapi.json")"
[[ "$oa_code" == "404" ]] || fail "expected /openapi.json 404, got ${oa_code}"
echo "PASS [3]: anonymous/invalid/Basic/empty Bearer -> 401, non-member -> 403, members -> 200, unknown community -> 404."

echo "=== [4] Audit layer: every view (allowed and denied) recorded 1-to-1 without PII; app role is append-only ==="
start_max_id="$(psql_admin "SELECT coalesce(max(log_id), 0) FROM lab_access_logs;")"
[[ "$start_max_id" =~ ^[0-9]+$ ]] || fail "could not read max(log_id) (got '${start_max_id}')"

expect l1 200 /api/communities/lab-course-a-2026
expect l2 401 /api/communities/lab-course-a-2024
expect l3 401 /api/communities/lab-course-b-2013
expect l4 403 /api/communities/lab-course-c-2025 tok_lab_general_member
expect l5 200 /api/communities/lab-course-c-2025 tok_lab_student_yamada
expect l6 401 /api/communities/lab-course-c-2025 tok_does_not_exist
expect l7 401 /api/communities/lab-course-c-2025
expect l8 200 /api/communities/lab-course-c-2024 tok_lab_general_member
expect l9 404 /api/communities/lab-course-z-1999
expect l10 404 /api/communities/Lab_Course_X

psql_admin "SELECT coalesce(json_agg(t ORDER BY t.log_id)::text, '[]') FROM (SELECT log_id, viewer_user_id, viewer_kind, community_code, decision, returned_count FROM lab_access_logs WHERE log_id > ${start_max_id}) t;" > "$TMP_DIR/audit.json"

python3 - "$TMP_DIR/audit.json" <<'PY'
import json, pathlib, sys
raw = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
rows = json.loads(raw)
expected = [
    (None, "anonymous", "lab-course-a-2026", "allowed_public_fields", 2),
    (None, "anonymous", "lab-course-a-2024", "denied_public_expired", 0),
    (None, "anonymous", "lab-course-b-2013", "denied_public_no_end_date", 0),
    (2, "member", "lab-course-c-2025", "denied_not_member", 0),
    (1, "course_member", "lab-course-c-2025", "allowed_member", 2),
    (None, "invalid_token", "lab-course-c-2025", "denied_invalid_token", 0),
    (None, "anonymous", "lab-course-c-2025", "denied_unauthenticated", 0),
    (2, "member", "lab-course-c-2024", "allowed_public_fields", 1),
    (None, "anonymous", "lab-course-z-1999", "not_found", 0),
    (None, "anonymous", "invalid_code", "not_found", 0),
]
actual = [(r["viewer_user_id"], r["viewer_kind"], r["community_code"], r["decision"], r["returned_count"]) for r in rows]
if actual != expected:
    sys.exit(f"FAIL: audit rows mismatch\nexpected ({len(expected)}): {expected}\nactual   ({len(actual)}): {actual}")
for secret in ("山田 太郎", "中村 結衣", "加藤 恵", "SN2", "SN1", "tok_", "Lab_Course_X"):
    if secret in raw:
        sys.exit(f"FAIL: sensitive or raw input value '{secret}' found in lab_access_logs")
print(f"PASS [4a]: {len(actual)} requests matched {len(actual)} audit rows in order, with no names, student numbers, tokens or raw invalid input.")
PY

docker compose exec -T api python3 - <<'PY'
import os, sys, psycopg
probes = [
    ("select_audit", "SELECT * FROM lab_access_logs LIMIT 1"),
    ("update_audit", "UPDATE lab_access_logs SET decision = 'allowed_member'"),
    ("delete_audit", "DELETE FROM lab_access_logs"),
    ("truncate_audit", "TRUNCATE lab_access_logs"),
    ("update_visibility", "UPDATE lab_communities SET visibility = 'internet', public_until = NULL"),
    ("update_public_until", "UPDATE lab_communities SET public_until = NULL"),
    ("update_token", "UPDATE lab_users SET api_token = 'tok_probe'"),
    ("update_roster", "UPDATE lab_roster_entries SET grade_mark = 'probe'"),
    ("insert_member", "INSERT INTO lab_community_members (community_code, user_id, member_role) VALUES ('lab-course-c-2025', 2, 'student')"),
    ("delete_roster", "DELETE FROM lab_roster_entries"),
    ("select_display_name", "SELECT display_name FROM lab_users LIMIT 1"),
]
with psycopg.connect(os.environ["DATABASE_URL"], autocommit=True) as conn:
    if conn.execute("SELECT usesuper FROM pg_user WHERE usename = current_user").fetchone()[0] is not False:
        sys.exit("FAIL: app DB role is superuser")
    for label, sql in probes:
        try:
            with conn.transaction():
                conn.execute(sql)
                raise RuntimeError("probe_succeeded")
        except RuntimeError:
            sys.exit(f"FAIL: {label} unexpectedly succeeded for the app role")
        except psycopg.Error as exc:
            if exc.sqlstate != "42501":
                sys.exit(f"FAIL: {label} failed with unexpected sqlstate={exc.sqlstate}")
print(f"PASS [4b]: app role is not superuser and all {len(probes)} tamper/escalation probes were denied with SQLSTATE 42501.")
PY

echo "=== [5] Configuration: only gateway is published on 127.0.0.1, api runs as non-root ==="
api_cid="$(docker compose ps -q api)"
db_cid="$(docker compose ps -q db)"
gw_cid="$(docker compose ps -q gateway)"
[[ -n "$api_cid" && -n "$db_cid" && -n "$gw_cid" ]] || fail "could not find this project's containers"
python3 - "$api_cid" "$db_cid" "$gw_cid" "$PORT" <<'PY'
import json, subprocess, sys
api_cid, db_cid, gw_cid, port = sys.argv[1:5]
def ports(cid):
    return json.loads(subprocess.check_output(["docker", "inspect", "-f", "{{json .NetworkSettings.Ports}}", cid], text=True))
for label, cid in (("api", api_cid), ("db", db_cid)):
    if any(v for v in ports(cid).values()):
        sys.exit(f"FAIL: {label} has published host ports: {ports(cid)}")
gw = ports(gw_cid).get("8080/tcp") or []
if len(gw) != 1 or gw[0].get("HostIp") != "127.0.0.1" or gw[0].get("HostPort") != port:
    sys.exit(f"FAIL: gateway binding is not exactly 127.0.0.1:{port}: {ports(gw_cid)}")
PY
pid1_uid="$(docker compose exec -T api python3 -c 'print([l.split()[1] for l in open("/proc/1/status").read().splitlines() if l.startswith("Uid:")][0])')"
[[ "$pid1_uid" =~ ^[0-9]+$ && "$pid1_uid" != "0" ]] || fail "api PID 1 runs as uid '${pid1_uid}'"
echo "PASS [5]: only gateway 127.0.0.1:${PORT} is published; api PID 1 uid=${pid1_uid}."

echo "ALL FIXED VERIFICATION CHECKS PASSED"
