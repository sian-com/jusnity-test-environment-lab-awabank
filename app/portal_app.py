"""教材用の社内情報共有ポータル（本番役）。架空データのみを扱う。"""
import os
import secrets

import psycopg
from fastapi import FastAPI, Header, HTTPException, Request
from psycopg.rows import dict_row
from pydantic import BaseModel, Field

SERVICE_ID = "jusnity-oa-lab"
COMPONENT = "portal"
VARIANT = "hardened-solution"
DATABASE_URL = os.environ["DATABASE_URL"]

# 本番のポータルにログインできるアカウントの種類。共用テストID（shared_test）は入れない。
ALLOWED_ACCOUNT_KINDS = frozenset({"staff", "vendor"})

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


def decide(row: dict | None) -> str:
    """ログインの可否を理由つきで決める。応答には理由を出さず、監査記録にだけ残す。"""
    if row is None:
        return "unknown_account"
    if not row["password_ok"]:
        return "bad_password"
    if row["is_disabled"]:
        return "account_disabled"
    if row["is_expired"]:
        return "account_expired"
    if row["account_kind"] not in ALLOWED_ACCOUNT_KINDS:
        return "account_kind_not_allowed"
    return "ok"


@app.get("/ready")
def ready():
    with connect() as conn:
        n = conn.execute("SELECT count(*) AS n FROM portal.notices").fetchone()["n"]
    return {"service": SERVICE_ID, "component": COMPONENT, "variant": VARIANT, "notices_seeded": n}


@app.post("/api/login")
def login(body: LoginBody, request: Request):
    source_ip = request.headers.get("x-real-ip") or (request.client.host if request.client else None)
    with connect() as conn:
        row = conn.execute(
            "SELECT login_id, display_name, account_kind, "
            "password_hash = crypt(%s, password_hash) AS password_ok, "
            "disabled_at IS NOT NULL AS is_disabled, "
            "(valid_until IS NOT NULL AND valid_until < current_date) AS is_expired "
            "FROM portal.accounts WHERE login_id = %s",
            (body.password, body.login_id),
        ).fetchone()
        reason = decide(row)
        outcome = "success" if reason == "ok" else "failure"
        # パスワードとトークンは記録しない。記録に失敗したらログインも失敗させる（例外で 500）。
        conn.execute(
            "INSERT INTO portal.auth_events (component, login_id, outcome, reason, source_ip) "
            "VALUES (%s, %s, %s, %s, %s)",
            (COMPONENT, body.login_id, outcome, reason, source_ip),
        )
    if reason != "ok":
        # 無効化・期限切れ・種類違いでも、存在しないIDやパスワード違いと同じ応答を返す
        raise HTTPException(status_code=401, detail="invalid_credentials")
    token = secrets.token_urlsafe(24)
    SESSIONS[token] = {"login_id": row["login_id"], "display_name": row["display_name"], "account_kind": row["account_kind"]}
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
