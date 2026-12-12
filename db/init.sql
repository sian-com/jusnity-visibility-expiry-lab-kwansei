-- 教材用の架空データベース初期化スクリプト（solution：最小権限・追記専用の閲覧記録。実在の人物・学校・サービス・認証情報は含まない）
-- 公開期限（public_until）は DB を初期化した時刻（空のボリュームで初めて起動した時刻）からの相対値で入れる（いつ初期化しても「期限切れ」「期限内」の関係が同じになるように）
-- このファイルは空のボリュームでの初回起動時にしか実行されない。書き換えたら docker compose down -v してから起動し直すこと

CREATE ROLE lab_app WITH
    LOGIN
    PASSWORD 'lab_app_demo_pass'
    NOSUPERUSER
    NOCREATEDB
    NOCREATEROLE
    NOINHERIT
    NOREPLICATION
    NOBYPASSRLS;

REVOKE ALL ON DATABASE lab_community FROM PUBLIC;
REVOKE ALL ON SCHEMA public FROM PUBLIC;
GRANT CONNECT ON DATABASE lab_community TO lab_app;
GRANT USAGE ON SCHEMA public TO lab_app;

-- 架空 SNS の利用者（履修者・講師・授業と無関係の一般会員）
CREATE TABLE lab_users (
    user_id INTEGER PRIMARY KEY,
    api_token TEXT NOT NULL UNIQUE,
    display_name TEXT NOT NULL,
    user_kind TEXT NOT NULL CHECK (user_kind IN ('student', 'instructor', 'general'))
);

INSERT INTO lab_users (user_id, api_token, display_name, user_kind) VALUES
    (1, 'tok_lab_student_yamada', '山田 太郎', 'student'),
    (2, 'tok_lab_general_member', '架空 一般会員', 'general'),
    (3, 'tok_lab_instructor', '架空 講師', 'instructor');

-- 授業科目・開設年度ごとの授業用コミュニティ
--   visibility: internet（ログインの有無を問わず閲覧可）／members（ログインした会員なら閲覧可）／course（コミュニティのメンバーだけ）
--   public_until: internet 公開を続けてよい期限（NULL は期限なし）
--   hide_sensitive_fields: インターネット公開のときに氏名・レポート・コメント以外の項目を隠すか（コミュニティごとの設定）
CREATE TABLE lab_communities (
    community_code TEXT PRIMARY KEY,
    title TEXT NOT NULL,
    course_year INTEGER NOT NULL,
    visibility TEXT NOT NULL CHECK (visibility IN ('internet', 'members', 'course')),
    public_until TIMESTAMPTZ,
    public_purpose TEXT,
    hide_sensitive_fields BOOLEAN NOT NULL DEFAULT FALSE
);

INSERT INTO lab_communities (community_code, title, course_year, visibility, public_until, public_purpose, hide_sensitive_fields) VALUES
    ('lab-course-a-2024', '架空講義A（2024年度）', 2024, 'internet', now() - interval '400 days', '成果発表期間の一時公開', FALSE),
    ('lab-course-a-2026', '架空講義A（2026年度）', 2026, 'internet', now() + interval '20 days', '履修者確定前の資料提供', TRUE),
    ('lab-course-b-2026', '架空講義B（2026年度）', 2026, 'internet', now() + interval '5 days', '成果発表期間の一時公開', FALSE),
    ('lab-course-b-2013', '架空講義B（2013年度）', 2013, 'internet', NULL, '履修者確定前の資料提供', FALSE),
    ('lab-course-c-2025', '架空講義C（2025年度）', 2025, 'course', NULL, NULL, FALSE),
    ('lab-course-c-2024', '架空講義C（2024年度）', 2024, 'members', NULL, NULL, FALSE);

CREATE TABLE lab_community_members (
    community_code TEXT NOT NULL REFERENCES lab_communities(community_code),
    user_id INTEGER NOT NULL REFERENCES lab_users(user_id),
    member_role TEXT NOT NULL CHECK (member_role IN ('student', 'instructor')),
    PRIMARY KEY (community_code, user_id)
);

INSERT INTO lab_community_members (community_code, user_id, member_role) VALUES
    ('lab-course-a-2024', 3, 'instructor'),
    ('lab-course-a-2026', 3, 'instructor'),
    ('lab-course-a-2026', 1, 'student'),
    ('lab-course-b-2026', 3, 'instructor'),
    ('lab-course-b-2013', 3, 'instructor'),
    ('lab-course-c-2025', 3, 'instructor'),
    ('lab-course-c-2025', 1, 'student'),
    ('lab-course-c-2024', 3, 'instructor');

-- コミュニティに載っている履修者の情報（すべて架空）
CREATE TABLE lab_roster_entries (
    entry_id SERIAL PRIMARY KEY,
    community_code TEXT NOT NULL REFERENCES lab_communities(community_code),
    full_name TEXT NOT NULL,
    student_number TEXT NOT NULL,
    grade_mark TEXT NOT NULL,
    birth_date DATE NOT NULL,
    hometown TEXT NOT NULL,
    blood_type TEXT NOT NULL,
    self_intro TEXT NOT NULL,
    report_title TEXT NOT NULL,
    comment_body TEXT NOT NULL
);

INSERT INTO lab_roster_entries (community_code, full_name, student_number, grade_mark, birth_date, hometown, blood_type, self_intro, report_title, comment_body) VALUES
    ('lab-course-a-2024', '田中 健太', 'SN24-0101', '優（85点）', '2004-06-03', '東京都サンプル区', 'A型',
     '趣味は登山。連絡先メモ: 090-0000-0011 / kenta.tanaka@example.invalid', '情報社会と匿名性（最終レポート）', '発表資料を添付しました。'),
    ('lab-course-a-2024', '伊藤 彩', 'SN24-0102', '良（74点）', '2004-11-21', '東京都サンプル区', 'O型',
     '趣味は写真。', 'SNSの公開範囲を考える（最終レポート）', '先生、質問への回答ありがとうございました。'),
    ('lab-course-a-2026', '山田 太郎', 'SN26-0201', '未評価（12点暫定）', '2006-04-12', '東京都サンプル区', 'B型',
     '趣味は読書。連絡先メモ: 090-0000-0021', '初回課題：ネット上の自己紹介', '初回の課題を提出します。'),
    ('lab-course-a-2026', '佐藤 花子', 'SN26-0202', '未評価（15点暫定）', '2006-09-30', '東京都サンプル区', 'AB型',
     '趣味は料理。', '初回課題：情報の公開と共有', 'よろしくお願いします。'),
    ('lab-course-b-2026', '鈴木 一郎', 'SN26-0301', '秀（92点）', '2005-02-14', '東京都サンプル区', 'A型',
     '趣味はプログラミング。連絡先メモ: 090-0000-0031 / ichiro.suzuki@example.invalid', '成果発表：地域サークルの情報発信', '発表スライドを公開しました。'),
    ('lab-course-b-2026', '高橋 美咲', 'SN26-0302', '優（88点）', '2005-07-07', '東京都サンプル区', 'O型',
     '趣味は音楽。', '成果発表：学内イベントの記録', '外部の方のコメントをお待ちしています。'),
    ('lab-course-b-2013', '渡辺 翔', 'SN13-0401', '可（63点）', '1994-01-19', '東京都サンプル区', 'B型',
     '趣味はサッカー。連絡先メモ: 090-0000-0041', '2013年度 期末レポート', '13年前の投稿です。'),
    ('lab-course-c-2025', '中村 結衣', 'SN25-0501', '優（81点）', '2005-12-01', '東京都サンプル区', 'A型',
     '趣味は映画。連絡先メモ: 090-0000-0051 / yui.nakamura@example.invalid', 'ゼミ内報告：個人情報の扱い', '履修者だけに共有します。'),
    ('lab-course-c-2025', '小林 大輔', 'SN25-0502', '良（70点）', '2005-03-25', '東京都サンプル区', 'O型',
     '趣味は釣り。', 'ゼミ内報告：授業の振り返り', '次回までに修正します。'),
    ('lab-course-c-2024', '加藤 恵', 'SN24-0601', '秀（95点）', '2004-08-08', '東京都サンプル区', 'AB型',
     '趣味は旅行。連絡先メモ: 090-0000-0061 / megumi.kato@example.invalid', '活動報告：外部評価を受けて', '外部メンターの方へ。');

-- 閲覧の記録（層4：許可・拒否の両方を、氏名・学生番号・トークンを含まない値だけで追記する）
CREATE TABLE lab_access_logs (
    log_id SERIAL PRIMARY KEY,
    occurred_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    viewer_user_id INTEGER,
    viewer_kind TEXT NOT NULL CHECK (viewer_kind IN ('anonymous', 'member', 'course_member', 'invalid_token')),
    community_code TEXT NOT NULL CHECK (community_code ~ '^[a-z0-9-]{1,64}$' OR community_code = 'invalid_code'),
    decision TEXT NOT NULL CHECK (decision IN (
        'allowed_member', 'allowed_public_fields',
        'denied_public_expired', 'denied_public_no_end_date',
        'denied_unauthenticated', 'denied_not_member', 'denied_invalid_token', 'not_found'
    )),
    returned_count INTEGER NOT NULL DEFAULT 0 CHECK (returned_count >= 0)
);

REVOKE ALL ON ALL TABLES IN SCHEMA public FROM PUBLIC;
REVOKE ALL ON ALL SEQUENCES IN SCHEMA public FROM PUBLIC;

-- 閲覧に要る表は SELECT だけ（公開範囲・期限・メンバーの書き換え、名簿の削除はできない）
GRANT SELECT (user_id, api_token, user_kind) ON lab_users TO lab_app;
GRANT SELECT ON lab_communities TO lab_app;
GRANT SELECT ON lab_community_members TO lab_app;
GRANT SELECT ON lab_roster_entries TO lab_app;

-- 閲覧の記録は追記（INSERT）だけ。アプリのロールからの参照・更新・削除は 42501 で拒否される
GRANT INSERT (viewer_user_id, viewer_kind, community_code, decision, returned_count) ON lab_access_logs TO lab_app;
GRANT USAGE ON SEQUENCE lab_access_logs_log_id_seq TO lab_app;
