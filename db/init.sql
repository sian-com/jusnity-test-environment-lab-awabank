-- 教材用の架空データのみ。実在の人物・会社・口座・認証情報は含まない。
-- 構成（教材上の仮定）：
--   portal  スキーマ = 社内情報共有ポータル（本番役）のデータ
--   検証環境（テスト環境役）は solution で廃止済み。sandbox スキーマ・顧客データ・接続ロールは作らない。
CREATE EXTENSION IF NOT EXISTS pgcrypto;

CREATE SCHEMA portal;

-- アカウント台帳（本番と検証環境で共用している、という教材上の仮定）
CREATE TABLE portal.accounts (
    account_id    serial PRIMARY KEY,
    login_id      text NOT NULL UNIQUE,
    display_name  text NOT NULL,
    account_kind  text NOT NULL CHECK (account_kind IN ('staff', 'vendor', 'shared_test')),
    password_hash text NOT NULL,
    valid_until   date,
    disabled_at   timestamptz,
    note          text NOT NULL DEFAULT ''
);

INSERT INTO portal.accounts (login_id, display_name, account_kind, password_hash, valid_until, disabled_at, note) VALUES
  ('lab_staff_01', '架空 職員A', 'staff', crypt('Staff01-demo-pass', gen_salt('bf', 8)), NULL, NULL, '情報共有ポータルの通常利用者'),
  ('lab_staff_02', '架空 職員B', 'staff', crypt('Staff02-demo-pass', gen_salt('bf', 8)), NULL, NULL, '情報共有ポータルの通常利用者'),
  ('lab_test_shared', '検証用共用ID', 'shared_test', crypt('test1234', gen_salt('bf', 8)), NULL, now(), '棚卸しで無効化（2021年のシステム更改テスト用の共用ID）'),
  ('lab_vendor_old', '旧委託先 作業ID', 'vendor', crypt('Vendor-2021-pass', gen_salt('bf', 8)), NULL, '2021-10-01 09:00:00+09', '契約終了時に無効化の記録だけ付けた'),
  ('lab_contract_2021', '期間限定 作業ID', 'vendor', crypt('Contract-2021-pass', gen_salt('bf', 8)), '2021-09-30', NULL, '有効期限を過ぎた期間限定ID');

CREATE TABLE portal.notices (
    notice_id serial PRIMARY KEY,
    title     text NOT NULL,
    body      text NOT NULL,
    posted_on date NOT NULL
);

INSERT INTO portal.notices (title, body, posted_on) VALUES
  ('全社掲示：年末年始の窓口体制', '年末年始の窓口体制を掲示します（架空の掲示）。', '2026-12-01'),
  ('情報共有：文書管理規程の改定', '文書管理規程の改定点を共有します（架空の掲示）。', '2026-11-20'),
  ('連絡：検証環境の棚卸し依頼', '各部署は利用中の検証環境を台帳と照合してください（架空の掲示）。', '2026-11-10');

-- 環境台帳（目的・責任部署・廃止予定日）
CREATE TABLE portal.environments (
    env_code   text PRIMARY KEY,
    purpose    text NOT NULL,
    owner_dept text NOT NULL,
    status     text NOT NULL CHECK (status IN ('active', 'retired')),
    retire_on  date,
    retired_at timestamptz,
    note       text NOT NULL DEFAULT ''
);

INSERT INTO portal.environments (env_code, purpose, owner_dept, status, retire_on, retired_at, note) VALUES
  ('oa-portal', '社内情報共有（本番）', '架空 システム部', 'active', NULL, NULL, ''),
  ('oa-sandbox', '2021年のシステム更改に伴う開発・テスト', '架空 システム部', 'retired', '2021-09-30', now(), '廃止済み：サービス・経路・直通ポート・接続ロールを撤去し、残存データを消去');

-- ログイン試行の監査記録（アプリは INSERT だけできる）
CREATE TABLE portal.auth_events (
    event_id    bigserial PRIMARY KEY,
    occurred_at timestamptz NOT NULL DEFAULT now(),
    component   text NOT NULL,
    login_id    text NOT NULL,
    outcome     text NOT NULL,
    reason      text NOT NULL,
    source_ip   text
);

-- 開発完了後に残っていた顧客データ（sandbox.customer_extract / sandbox.ai_work_corpus）は消去済み。
-- 検証環境に顧客データを持ち込まない（必要なら架空データで作る）。

-- 接続ロール（検証環境の sandbox_app は廃止に合わせて作らない）
CREATE ROLE portal_app LOGIN PASSWORD 'portal_app_demo_pass';

REVOKE CREATE ON SCHEMA public FROM PUBLIC;

GRANT USAGE ON SCHEMA portal TO portal_app;
GRANT SELECT ON portal.accounts, portal.notices, portal.environments TO portal_app;
-- 監査記録は追記だけ（読み出し・書き換え・削除はできない）
GRANT INSERT ON portal.auth_events TO portal_app;
GRANT USAGE ON SEQUENCE portal.auth_events_event_id_seq TO portal_app;
