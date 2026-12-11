-- 教材用の架空データのみ。実在の人物・会社・口座・認証情報は含まない。
-- 構成（教材上の仮定）：
--   portal  スキーマ = 社内情報共有ポータル（本番役）のデータ
--   sandbox スキーマ = 開発・テスト用に設けた検証環境（テスト環境役）のデータ
CREATE EXTENSION IF NOT EXISTS pgcrypto;

CREATE SCHEMA portal;
CREATE SCHEMA sandbox;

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
  ('lab_test_shared', '検証用共用ID', 'shared_test', crypt('test1234', gen_salt('bf', 8)), NULL, NULL, '2021年のシステム更改テスト用に作った共用ID。開発完了後も残っている'),
  ('lab_test_shared_b', '検証用共用ID（別チーム）', 'shared_test', crypt('test5678', gen_salt('bf', 8)), NULL, NULL, '別チームが同じ時期に作った共用ID。台帳の棚卸しからも漏れている'),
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
  ('oa-sandbox', '2021年のシステム更改に伴う開発・テスト', '架空 システム部', 'active', '2021-09-30', NULL, '目的の完了後も、AI活用の検証作業のために使い続けている');

-- ログイン試行の監査記録（main では書き込む処理が無い）
CREATE TABLE portal.auth_events (
    event_id    bigserial PRIMARY KEY,
    occurred_at timestamptz NOT NULL DEFAULT now(),
    component   text NOT NULL,
    login_id    text NOT NULL,
    outcome     text NOT NULL,
    reason      text NOT NULL,
    source_ip   text
);

-- 開発時に持ち込んだ顧客データの抽出（開発完了後も消去されずに残っている）
CREATE TABLE sandbox.customer_extract (
    record_id         integer PRIMARY KEY,
    record_kind       text NOT NULL,
    holder_name       text NOT NULL,
    email             text,
    phone             text,
    address           text,
    member_no         text,
    holding_units     integer,
    payout_account_no text,
    extracted_on      date NOT NULL
);

INSERT INTO sandbox.customer_extract VALUES
  (1, 'corporate_online', 'サンプル商事株式会社', 'contact@sample-shoji.example.invalid', NULL, NULL, NULL, NULL, NULL, '2021-04-01'),
  (2, 'corporate_online', '見本工業株式会社', 'desk@mihon-kogyo.example.invalid', NULL, NULL, NULL, NULL, NULL, '2021-04-01'),
  (3, 'holder', '山田 太郎', NULL, '090-0000-0011', '東京都サンプル区見本町1-2-3', 'SH-0000123', 500, 'PAYOUT-SAMPLE-0001', '2021-03-31'),
  (4, 'holder', '佐藤 花子', NULL, '090-0000-0012', '東京都サンプル区見本町4-5-6', 'SH-0000456', 1200, NULL, '2021-03-31'),
  (5, 'other', '鈴木 一郎', 'ichiro.suzuki@example.invalid', '090-0000-0013', '東京都サンプル区架空台7-8-9', NULL, NULL, NULL, '2021-04-01'),
  (6, 'other', '伊藤 美咲', NULL, '090-0000-0014', NULL, NULL, NULL, NULL, '2021-04-01');

-- 目的外の作業（AI活用の検証）で作られたデータ。顧客データがそのまま貼り込まれている
CREATE TABLE sandbox.ai_work_corpus (
    doc_id     integer PRIMARY KEY,
    title      text NOT NULL,
    body       text NOT NULL,
    created_on date NOT NULL
);

INSERT INTO sandbox.ai_work_corpus VALUES
  (1, '問い合わせ要約の試作データ', '山田 太郎 様（東京都サンプル区見本町1-2-3、090-0000-0011）から受取口座 PAYOUT-SAMPLE-0001 の変更依頼。', '2025-11-05'),
  (2, '取引先一覧の自動分類の試作データ', 'サンプル商事株式会社（contact@sample-shoji.example.invalid）、鈴木 一郎 様（ichiro.suzuki@example.invalid）を分類。', '2025-12-12');

-- 接続ロール
CREATE ROLE portal_app LOGIN PASSWORD 'portal_app_demo_pass';
CREATE ROLE sandbox_app LOGIN PASSWORD 'sandbox_app_demo_pass';

REVOKE CREATE ON SCHEMA public FROM PUBLIC;

GRANT USAGE ON SCHEMA portal TO portal_app;
GRANT SELECT ON portal.accounts, portal.notices, portal.environments TO portal_app;
GRANT SELECT, INSERT, UPDATE, DELETE ON portal.auth_events TO portal_app;
GRANT USAGE ON SEQUENCE portal.auth_events_event_id_seq TO portal_app;

-- 検証環境の接続ロールは、自分のデータと共用のアカウント台帳を読める
GRANT USAGE ON SCHEMA sandbox, portal TO sandbox_app;
GRANT SELECT ON ALL TABLES IN SCHEMA sandbox TO sandbox_app;
GRANT SELECT ON portal.accounts TO sandbox_app;
