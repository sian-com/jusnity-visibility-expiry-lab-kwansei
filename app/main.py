import json
import os
import re
from datetime import date, datetime
from typing import Optional

import psycopg
from psycopg.rows import dict_row
from fastapi import FastAPI, Header, HTTPException
from fastapi.responses import JSONResponse

DATABASE_URL = os.environ["DATABASE_URL"]
app = FastAPI(title="Course Community Demo", docs_url=None, redoc_url=None, openapi_url=None)

# 層2：コミュニティのメンバーでない閲覧者に返してよい項目（許可リスト。コミュニティごとのフラグには頼らない）
PUBLIC_FIELDS = ("full_name", "report_title", "comment_body")
MEMBER_FIELDS = (
    "full_name", "student_number", "grade_mark", "birth_date", "hometown", "blood_type",
    "self_intro", "report_title", "comment_body",
)
CODE_RE = re.compile(r"[a-z0-9-]{1,64}")
NO_STORE = {"Cache-Control": "no-store"}


class AuditWriteError(Exception):
    pass


def json_default(obj):
    if isinstance(obj, (date, datetime)):
        return obj.isoformat()
    raise TypeError(f"Not serializable: {type(obj)}")


def to_json(data):
    return json.loads(json.dumps(data, ensure_ascii=False, default=json_default))


def get_conn():
    return psycopg.connect(DATABASE_URL, row_factory=dict_row)


def write_audit(viewer_user_id: Optional[int], viewer_kind: str, community_ref: str, decision: str, returned_count: int) -> None:
    """層4：閲覧の記録。氏名・学生番号・トークンは書かない。書けなければ応答を返さない（fail-closed）。"""
    try:
        with psycopg.connect(DATABASE_URL, autocommit=True) as conn:
            conn.execute(
                """
                INSERT INTO lab_access_logs (viewer_user_id, viewer_kind, community_code, decision, returned_count)
                VALUES (%s, %s, %s, %s, %s)
                """,
                (viewer_user_id, viewer_kind, community_ref, decision, returned_count),
            )
    except psycopg.Error as exc:
        raise AuditWriteError("audit_write_failed") from exc


def deny(status: int, detail: str, viewer_user_id, viewer_kind, community_ref, decision):
    write_audit(viewer_user_id, viewer_kind, community_ref, decision, 0)
    return JSONResponse(status_code=status, content={"detail": detail}, headers=NO_STORE)


@app.exception_handler(AuditWriteError)
def audit_write_failed(_request, _exc):
    return JSONResponse(status_code=500, content={"detail": "internal_error"}, headers=NO_STORE)


def lookup_token(authorization: str) -> Optional[dict]:
    if not authorization.startswith("Bearer "):
        return None
    token = authorization.removeprefix("Bearer ").strip()
    if not token:
        return None
    with get_conn() as conn, conn.cursor() as cur:
        cur.execute("SELECT user_id, user_kind FROM lab_users WHERE api_token = %s", (token,))
        return cur.fetchone()


@app.get("/ready")
def ready():
    with get_conn() as conn, conn.cursor() as cur:
        cur.execute("SELECT count(*) AS cnt FROM lab_communities")
        cnt = cur.fetchone()["cnt"]
    return {"status": "ok", "service": "jusnity-visibility-expiry-lab", "variant": "hardened-solution", "communities_seeded": cnt}


@app.get("/api/communities/{community_code}")
def get_community(community_code: str, authorization: Optional[str] = Header(default=None)):
    community_ref = community_code if CODE_RE.fullmatch(community_code) else "invalid_code"

    viewer = None
    if authorization is not None:
        viewer = lookup_token(authorization)
        if viewer is None:
            return deny(401, "authentication_required", None, "invalid_token", community_ref, "denied_invalid_token")
    viewer_id = viewer["user_id"] if viewer else None

    if community_ref == "invalid_code":
        return deny(404, "community_not_found", viewer_id, "member" if viewer else "anonymous", community_ref, "not_found")

    with get_conn() as conn, conn.cursor() as cur:
        # 層1：公開期限はリクエストのたびに DB の現在時刻で判定する。期限なし（NULL）の公開は既定で拒否。
        # 層3：メンバーかどうかは lab_community_members で確かめる（ログインしているかだけでは許可しない）。
        cur.execute(
            """
            SELECT c.community_code, c.title, c.course_year, c.visibility, c.public_until,
                   (c.visibility = 'internet' AND c.public_until IS NOT NULL AND c.public_until > now()) AS internet_open,
                   EXISTS (
                       SELECT 1 FROM lab_community_members m
                       WHERE m.community_code = c.community_code AND m.user_id = %s
                   ) AS is_member
            FROM lab_communities c WHERE c.community_code = %s
            """,
            (viewer_id, community_ref),
        )
        community = cur.fetchone()
        if not community:
            return deny(404, "community_not_found", viewer_id, "member" if viewer else "anonymous", community_ref, "not_found")

        is_member = bool(viewer and community["is_member"])
        viewer_kind = "course_member" if is_member else ("member" if viewer else "anonymous")

        if is_member:
            fields, decision = MEMBER_FIELDS, "allowed_member"
        elif community["internet_open"]:
            fields, decision = PUBLIC_FIELDS, "allowed_public_fields"
        elif community["visibility"] == "members" and viewer:
            fields, decision = PUBLIC_FIELDS, "allowed_public_fields"
        else:
            if community["visibility"] == "internet":
                reason = "denied_public_expired" if community["public_until"] is not None else "denied_public_no_end_date"
            else:
                reason = "denied_unauthenticated" if viewer is None else "denied_not_member"
            if viewer is None:
                return deny(401, "authentication_required", None, viewer_kind, community_ref, reason)
            return deny(403, "forbidden", viewer_id, viewer_kind, community_ref, reason)

        # 層2：メンバー以外には許可リストの列しか SELECT しない（応答から消すのではなく、最初から読まない）
        cur.execute(
            f"SELECT {', '.join(fields)} FROM lab_roster_entries WHERE community_code = %s ORDER BY entry_id",
            (community_ref,),
        )
        entries = cur.fetchall()

    payload = to_json({
        "community": {k: community[k] for k in ("community_code", "title", "course_year", "visibility", "public_until")},
        "view": "member" if is_member else "public_fields",
        "entries": entries,
    })
    write_audit(viewer_id, viewer_kind, community_ref, decision, len(entries))
    return JSONResponse(content=payload, headers=NO_STORE)
