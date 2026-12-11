"""教材用の社内情報共有ポータル（本番役）。架空データのみを扱う。"""
import os
import secrets

import psycopg
from fastapi import FastAPI, Header, HTTPException
from psycopg.rows import dict_row
from pydantic import BaseModel, Field

SERVICE_ID = "jusnity-oa-lab"
COMPONENT = "portal"
VARIANT = "vulnerable-main"
DATABASE_URL = os.environ["DATABASE_URL"]

app = FastAPI(title="lab_oa_portal", docs_url=None, redoc_url=None, openapi_url=None)

# token -> {login_id, display_name, account_kind}（教材のため1プロセスのメモリに保持）
SESSIONS: dict[str, dict] = {}


def connect():
    return psycopg.connect(DATABASE_URL, row_factory=dict_row, autocommit=True)


class LoginBody(BaseModel):
    login_id: str = Field(min_length=1, max_length=64)
    password: str = Field(min_length=1, max_length=128)


def require_session(authorization: str | None) -> dict:
    if not authorization or not authorization.startswith("Bearer "):
        raise HTTPException(status_code=401, detail="authentication_required")
    sess = SESSIONS.get(authorization[len("Bearer "):].strip())
    if sess is None:
        raise HTTPException(status_code=401, detail="authentication_required")
    return sess


@app.get("/ready")
def ready():
    with connect() as conn:
        n = conn.execute("SELECT count(*) AS n FROM portal.notices").fetchone()["n"]
    return {"service": SERVICE_ID, "component": COMPONENT, "variant": VARIANT, "notices_seeded": n}


@app.post("/api/login")
def login(body: LoginBody):
    # 脆弱性（教材上の仮定）：ID とパスワードが合えば通す。
    # 無効化（disabled_at）・有効期限（valid_until）・共用テストID（account_kind）を見ていない。
    # ログイン試行を portal.auth_events に記録する処理も無い。
    with connect() as conn:
        row = conn.execute(
            "SELECT login_id, display_name, account_kind FROM portal.accounts "
            "WHERE login_id = %s AND password_hash = crypt(%s, password_hash)",
            (body.login_id, body.password),
        ).fetchone()
    if row is None:
        raise HTTPException(status_code=401, detail="invalid_credentials")
    token = secrets.token_urlsafe(24)
    SESSIONS[token] = dict(row)
    return {"token": token, "login_id": row["login_id"], "display_name": row["display_name"]}


@app.get("/api/notices")
def notices(authorization: str | None = Header(default=None)):
    require_session(authorization)
    with connect() as conn:
        rows = conn.execute(
            "SELECT notice_id, title, body, posted_on::text AS posted_on FROM portal.notices ORDER BY notice_id"
        ).fetchall()
    return {"items": rows}


@app.get("/api/environments")
def environments(authorization: str | None = Header(default=None)):
    require_session(authorization)
    with connect() as conn:
        rows = conn.execute(
            "SELECT env_code, purpose, owner_dept, status, retire_on::text AS retire_on, "
            "retired_at::text AS retired_at, note FROM portal.environments ORDER BY env_code"
        ).fetchall()
    return {"items": rows}
