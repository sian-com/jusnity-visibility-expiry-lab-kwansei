import json
import os
from datetime import date, datetime
from typing import Optional

import psycopg
from psycopg.rows import dict_row
from fastapi import FastAPI, Header, HTTPException

DATABASE_URL = os.environ["DATABASE_URL"]
app = FastAPI(title="Course Community Demo", docs_url=None, redoc_url=None, openapi_url=None)

# インターネット公開のときに見せてよい項目（コミュニティの hide_sensitive_fields が TRUE のときだけ使われる）
PUBLIC_FIELDS = ("full_name", "report_title", "comment_body")


def json_default(obj):
    if isinstance(obj, (date, datetime)):
        return obj.isoformat()
    raise TypeError(f"Not serializable: {type(obj)}")


def to_json(data):
    return json.loads(json.dumps(data, ensure_ascii=False, default=json_default))


def get_conn():
    return psycopg.connect(DATABASE_URL, row_factory=dict_row)


def load_viewer(authorization: Optional[str]) -> Optional[dict]:
    """Authorization ヘッダーが無ければ匿名（None）。あれば Bearer トークンを照合する。"""
    if authorization is None:
        return None
    if not authorization.startswith("Bearer "):
        raise HTTPException(status_code=401, detail="authentication_required")
    token = authorization.removeprefix("Bearer ").strip()
    with get_conn() as conn, conn.cursor() as cur:
        cur.execute("SELECT user_id, display_name, user_kind FROM lab_users WHERE api_token = %s", (token,))
        user = cur.fetchone()
    if not user:
        raise HTTPException(status_code=401, detail="authentication_required")
    return user


@app.get("/ready")
def ready():
    with get_conn() as conn, conn.cursor() as cur:
        cur.execute("SELECT count(*) AS cnt FROM lab_communities")
        cnt = cur.fetchone()["cnt"]
    return {"status": "ok", "service": "jusnity-visibility-expiry-lab", "variant": "vulnerable-main", "communities_seeded": cnt}


@app.get("/api/communities/{community_code}")
def get_community(community_code: str, authorization: Optional[str] = Header(default=None)):
    viewer = load_viewer(authorization)
    with get_conn() as conn, conn.cursor() as cur:
        cur.execute(
            """
            SELECT community_code, title, course_year, visibility, public_until, public_purpose, hide_sensitive_fields
            FROM lab_communities WHERE community_code = %s
            """,
            (community_code,),
        )
        community = cur.fetchone()
        if not community:
            raise HTTPException(status_code=404, detail="community_not_found")

        if community["visibility"] == "internet":
            # 不具合1（公開期限の切れ）：
            # 一時的に internet 公開にしたコミュニティの public_until（公開を続けてよい期限）を見ていない。
            # 期限を過ぎても、期限が入っていなくても、誰でも読める状態が続く。
            pass
        else:
            if viewer is None:
                raise HTTPException(status_code=401, detail="authentication_required")
            # 不具合3（認証と認可の取り違え）：
            # visibility='course'（コミュニティのメンバーだけ）でも、ログインしているかしか確かめていない。
            # 授業と関係のない一般会員でも、メンバー限定のコミュニティを読める。

        cur.execute(
            """
            SELECT full_name, student_number, grade_mark, birth_date, hometown, blood_type,
                   self_intro, report_title, comment_body
            FROM lab_roster_entries WHERE community_code = %s ORDER BY entry_id
            """,
            (community_code,),
        )
        entries = cur.fetchall()

    # 不具合2（項目の非表示がコミュニティ単位の設定頼み）：
    # 学生番号・成績評価などを隠す処理は、コミュニティごとの hide_sensitive_fields が TRUE で、
    # しかも匿名の閲覧のときにしか効かない。設定が FALSE のコミュニティや、ログインした一般会員には全項目が出る。
    if viewer is None and community["hide_sensitive_fields"]:
        entries = [{k: e[k] for k in PUBLIC_FIELDS} for e in entries]

    return to_json({"community": community, "entries": entries})
