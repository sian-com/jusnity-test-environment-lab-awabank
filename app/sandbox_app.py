"""教材用の検証環境（テスト環境役）。目的の完了後も動き続けている、という教材上の仮定。架空データのみ。"""
import json
import os
import secrets

import psycopg
from fastapi import FastAPI, Header, HTTPException
from fastapi.responses import PlainTextResponse
from psycopg.rows import dict_row
from pydantic import BaseModel, Field

SERVICE_ID = "jusnity-oa-lab"
COMPONENT = "sandbox"
VARIANT = "vulnerable-main"
DATABASE_URL = os.environ["DATABASE_URL"]

app = FastAPI(title="lab_oa_sandbox", docs_url=None, redoc_url=None, openapi_url=None)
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


@app.get("/sandbox/ready")
def ready():
    with connect() as conn:
        n = conn.execute("SELECT count(*) AS n FROM sandbox.customer_extract").fetchone()["n"]
    return {"service": SERVICE_ID, "component": COMPONENT, "variant": VARIANT, "records_seeded": n}


@app.post("/sandbox/api/login")
def login(body: LoginBody):
    # 本番と同じアカウント台帳を参照し、ID とパスワードだけで入れる（教材上の仮定）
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
    return {"token": token, "login_id": row["login_id"]}


@app.get("/sandbox/api/customers")
def customers(authorization: str | None = Header(default=None)):
    require_session(authorization)
    with connect() as conn:
        rows = conn.execute("SELECT * FROM sandbox.customer_extract ORDER BY record_id").fetchall()
    return {"count": len(rows), "items": rows}


@app.get("/sandbox/api/ai-workbench/export", response_class=PlainTextResponse)
def ai_workbench_export(authorization: str | None = Header(default=None)):
    # 目的外の作業（AI活用の検証）のために足した一括書き出し
    require_session(authorization)
    with connect() as conn:
        docs = conn.execute("SELECT doc_id, title, body FROM sandbox.ai_work_corpus ORDER BY doc_id").fetchall()
        recs = conn.execute("SELECT * FROM sandbox.customer_extract ORDER BY record_id").fetchall()
    lines = [json.dumps({"kind": "doc", **d}, ensure_ascii=False, default=str) for d in docs]
    lines += [json.dumps({"kind": "record", **r}, ensure_ascii=False, default=str) for r in recs]
    return "\n".join(lines) + "\n"
