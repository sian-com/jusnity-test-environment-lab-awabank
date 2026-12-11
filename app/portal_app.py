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

app = FastAPI(title="lab_oa_portal", docs_url=None, redoc_url=None, openapi_url=None)

# token -> {login_id, display_name}（教材のため1プロセスのメモリに保持）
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
def login(body: LoginBody, request: Request):
    source_ip = request.headers.get("x-real-ip") or (request.client.host if request.client else None)
    with connect() as conn:
        # 照合と可否の判定は DB の関数に任せる（無効化・期限切れ・共用テストIDの拒否も関数の中で行う）。
        # アプリ用ロールはパスワードハッシュを読めず、関数は理由コードと成功時の表示名しか返さない。
        # 理由コードは応答には出さず、監査記録にだけ残す。
        row = conn.execute(
            "SELECT reason, display_name FROM portal.check_login(%s, %s)",
            (body.login_id, body.password),
        ).fetchone()
        reason = row["reason"] if row else "unknown_account"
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
    SESSIONS[token] = {"login_id": body.login_id, "display_name": row["display_name"]}
    return {"token": token, "login_id": body.login_id, "display_name": row["display_name"]}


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
