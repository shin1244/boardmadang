-- 보드마당 운영 DB (PostgreSQL 16) 스키마 초안. 계획은 docs/data-platform.md에 있습니다.
--
-- 지금 서버는 DATA_DIR의 파일에 씁니다. 이 스키마는 서버가 Postgres에 직접 쓰게 바꿀 때의 목표 모양입니다.
-- 분석용으로 가공한 표(server/cmd/dbexport/schema.sql)와 달리, 서버가 읽고 쓰는 원본을 담습니다.
-- 날짜, 시간 길이, "판 수에 세는지" 같은 계산은 BigQuery 쪽 dbt에서 합니다.
--
-- 모든 표의 공통 규칙
-- - 기본 키가 있습니다.
-- - created_at, updated_at (timestamptz). updated_at은 트리거가 고칠 때마다 채웁니다.
--   Airflow는 표마다 "마지막으로 가져간 updated_at"부터 바뀐 행만 가져갑니다 (docs/data-platform.md).
-- - 행을 지우지 않고 deleted_at으로 표시합니다. 그래야 바뀐 행만 가져가는 방식에서도 지운 것이 BigQuery까지 갑니다.
--   예외: visits는 개인정보 처리방침대로 30일 뒤 실제로 지우고, BigQuery로 보내지 않습니다.
-- - 사람 id는 계정 m_…, 게스트 g_…, 탈퇴한 사람 gone, gone-0, gone-1 (게스트는 표가 없어 외래 키를 걸지 않습니다).
--   AI끼리 둔 가상 대국의 자리는 bot-0, bot-1입니다.
-- - 가상 데이터(AI끼리 둔 대국)는 simulation_id가 있습니다. NULL이면 진짜입니다.
--   가상 데이터는 운영 DB가 아니라 같은 스키마의 내 PC Postgres에 넣습니다 (docs/data-platform.md의 "가상 데이터").

BEGIN;

CREATE SCHEMA IF NOT EXISTS app;
SET search_path = app;

-- updated_at을 고칠 때마다 지금으로
CREATE FUNCTION set_updated_at() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  NEW.updated_at := now();
  RETURN NEW;
END $$;

CREATE DOMAIN country_code AS char(2) CHECK (VALUE ~ '^[A-Z]{2}$');
CREATE DOMAIN seat AS smallint CHECK (VALUE IN (0, 1));

-- ---- 계정 ----

-- 계정. 탈퇴하면 deleted_at을 채우고 개인정보(name, provider_sub)를 지웁니다
CREATE TABLE accounts (
  id               text PRIMARY KEY CHECK (id ~ '^m_[a-z0-9]+$'),
  provider         text NOT NULL CHECK (provider IN ('google', 'github', 'dev')),
  provider_sub     text,                          -- 로그인한 곳의 사용자 번호. 탈퇴하면 NULL. BigQuery로 보내지 않습니다
  name             text,                          -- 지금 이름. 탈퇴하면 NULL
  renamed_at       timestamptz,                   -- 마지막으로 이름을 바꾼 때
  suspended_until  timestamptz,                   -- 정지가 풀리는 때. 'infinity'면 영구, NULL이면 정지 아님
  created_at       timestamptz NOT NULL DEFAULT now(),
  updated_at       timestamptz NOT NULL DEFAULT now(),
  deleted_at       timestamptz,
  CHECK ((deleted_at IS NULL) = (provider_sub IS NOT NULL AND name IS NOT NULL))
);
CREATE UNIQUE INDEX accounts_login ON accounts (provider, provider_sub) WHERE deleted_at IS NULL;
CREATE UNIQUE INDEX accounts_name ON accounts (lower(name)) WHERE deleted_at IS NULL;

-- 이름 바꾼 기록 (개인정보 처리방침의 "바꾸기 전 이름 포함"). 탈퇴하면 지웁니다
CREATE TABLE account_names (
  account_id  text NOT NULL REFERENCES accounts (id),
  name        text NOT NULL,
  from_at     timestamptz NOT NULL,               -- 이 이름을 쓰기 시작한 때
  created_at  timestamptz NOT NULL DEFAULT now(),
  updated_at  timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (account_id, from_at)
);

-- ---- 게임 ----

-- 게임. 레포의 games/에 있는 게임은 source = 'repo'로 같이 둡니다 (대국이 가리킬 수 있게)
CREATE TABLE games (
  id              text PRIMARY KEY CHECK (id ~ '^[a-z0-9-]{1,40}$'),
  source          text NOT NULL CHECK (source IN ('repo', 'private', 'upload')),
  owner_id        text REFERENCES accounts (id),  -- 올린 사람 (올린 게임만)
  current_version text,
  listing         jsonb,                          -- listing.json (이름, 설명, 룰북, 난이도, 타이머 …)
  thumbnail       jsonb,
  clear           jsonb,                          -- 제작자 클리어 기보
  hidden          boolean NOT NULL DEFAULT false, -- 주인이 내림
  blocked         boolean NOT NULL DEFAULT false, -- 운영자가 내림
  created_at      timestamptz NOT NULL DEFAULT now(),
  updated_at      timestamptz NOT NULL DEFAULT now(),
  deleted_at      timestamptz
);

-- 올린 게임을 등록한 한 번 (같은 버전을 다시 등록해도 한 줄)
CREATE TABLE game_releases (
  id            bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  game_id       text NOT NULL REFERENCES games (id),
  version       text NOT NULL,
  published_at  timestamptz NOT NULL,
  created_at    timestamptz NOT NULL DEFAULT now(),
  updated_at    timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX game_releases_game ON game_releases (game_id, published_at);

-- ---- 가상 데이터 ----

-- AI끼리 대국을 만든 한 묶음. 대국(matches, ai_matches)의 simulation_id가 가리킵니다
CREATE TABLE simulations (
  id             bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  name           text NOT NULL,                   -- 예: "tictactoe hard vs easy 1만 판"
  game_id        text NOT NULL REFERENCES games (id),
  game_version   text,
  config         jsonb NOT NULL DEFAULT '{}',     -- 자리마다 모델 · 난이도 · 탐색 횟수, 시드, 가상 사용자 설정 등
  planned_games  integer,
  started_at     timestamptz NOT NULL DEFAULT now(),
  finished_at    timestamptz,
  note           text,
  created_at     timestamptz NOT NULL DEFAULT now(),
  updated_at     timestamptz NOT NULL DEFAULT now()
);

-- ---- 온라인 대국 (사람끼리, 그리고 가상 데이터의 AI끼리) ----

-- 끝난 대국 하나. 무효가 된 대국(desync, disagree, limit, shutdown)도 남깁니다
CREATE TABLE matches (
  id             text PRIMARY KEY CHECK (id ~ '^[A-HJ-NP-Z2-9]{10}$'),
  game_id        text NOT NULL REFERENCES games (id),
  game_version   text,
  seed           bigint NOT NULL CHECK (seed BETWEEN 0 AND 4294967295),
  timer_minutes  smallint,                        -- NULL이면 타이머 없음
  started_at     timestamptz NOT NULL,
  ended_at       timestamptz NOT NULL,
  reason         text NOT NULL CHECK (reason IN ('result', 'resign', 'left', 'timeout', 'agreed', 'spam',
                                                 'desync', 'disagree', 'limit', 'shutdown')),
  winner         seat,                            -- NULL이면 무승부나 무효
  clock_left0_ms integer,                         -- 끝났을 때 남은 시간 (타이머가 있을 때)
  clock_left1_ms integer,
  simulation_id  bigint REFERENCES simulations (id), -- 가상 데이터(AI끼리)면 그 묶음. NULL이면 진짜 대국
  created_at     timestamptz NOT NULL DEFAULT now(),
  updated_at     timestamptz NOT NULL DEFAULT now(),
  CHECK (ended_at >= started_at)
);
CREATE INDEX matches_game_ended ON matches (game_id, ended_at);
CREATE INDEX matches_simulation ON matches (simulation_id) WHERE simulation_id IS NOT NULL;

-- 대국에 앉은 사람이나 AI (대국마다 두 줄). 탈퇴하면 player_id를 gone-<자리>로, 이름과 나라를 NULL로 바꿉니다.
-- AI 자리(bot)는 가상 데이터에만 있고 bot_* 칸을 채웁니다
CREATE TABLE match_players (
  match_id     text NOT NULL REFERENCES matches (id),
  seat         seat NOT NULL,
  player_id    text NOT NULL,
  player_kind  text NOT NULL CHECK (player_kind IN ('member', 'guest', 'gone', 'bot')),
  player_name  text,                              -- 그때의 계정 이름
  country      country_code,                      -- 대국을 시작할 때 접속한 나라
  bot_model    text,                              -- 신경망 파일 (<해시>.onnx). 신경망 없이 롤아웃만 쓰는 AI면 NULL
  bot_level    text CHECK (bot_level IN ('easy', 'normal', 'hard')),
  bot_sims     integer CHECK (bot_sims > 0),      -- 행동마다 탐색 횟수
  created_at   timestamptz NOT NULL DEFAULT now(),
  updated_at   timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (match_id, seat),
  CHECK ((player_kind = 'bot') = (bot_sims IS NOT NULL)),
  CHECK (player_kind <> 'bot' OR (player_id ~ '^bot-[01]$' AND player_name IS NULL AND country IS NULL))
);
CREATE INDEX match_players_player ON match_players (player_id);

-- 대국의 행동 하나 (기보). 끝난 대국을 한 번에 넣고 고치지 않습니다
CREATE TABLE match_actions (
  match_id  text NOT NULL REFERENCES matches (id),
  seq       integer NOT NULL CHECK (seq >= 0),
  seat      seat NOT NULL,
  kind      text NOT NULL,                        -- click 또는 게임의 특수 행동
  row       smallint NOT NULL,
  col       smallint NOT NULL,
  at_ms     integer NOT NULL,                     -- 대국 시작부터
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (match_id, seq)
);

-- 대국 중에 연결이 끊긴 한 번
CREATE TABLE match_drops (
  match_id  text NOT NULL REFERENCES matches (id),
  n         smallint NOT NULL,
  seat      seat NOT NULL,
  at_ms     integer NOT NULL,
  back_ms   integer,                              -- 돌아온 때. NULL이면 못 돌아옴
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (match_id, n)
);

-- ---- AI 대국 ----

-- AI 대국 하나. 브라우저가 두는 동안 판을 통째로 다시 보내므로 같은 행을 여러 번 고칩니다 (updated_at이 바뀜).
-- 브라우저가 보고한 것이라 분석과 (검증한 뒤) AI 학습에만 씁니다
CREATE TABLE ai_matches (
  id            text PRIMARY KEY,
  game_id       text NOT NULL REFERENCES games (id),
  game_version  text,
  model         text,                             -- 신경망 파일 (<해시>.onnx)
  level         text NOT NULL CHECK (level IN ('easy', 'normal', 'hard')),
  sims          integer NOT NULL,
  human_seat    seat NOT NULL,
  player_id     text NOT NULL,
  player_kind   text NOT NULL CHECK (player_kind IN ('member', 'guest', 'gone')),
  player_name   text,
  country       country_code,
  seed          bigint NOT NULL CHECK (seed BETWEEN 0 AND 4294967295),
  started_at    timestamptz NOT NULL,
  ended_at      timestamptz,                      -- NULL이면 아직 두는 중이거나 끝내지 않고 나감
  reason        text CHECK (reason IN ('result', 'resign', 'stuck')),
  winner        seat,
  human_result  text CHECK (human_result IN ('win', 'lose', 'draw')),
  simulation_id bigint REFERENCES simulations (id), -- 가상 사용자가 AI와 둔 판이면 그 묶음. NULL이면 진짜
  created_at    timestamptz NOT NULL DEFAULT now(),
  updated_at    timestamptz NOT NULL DEFAULT now(),
  CHECK ((ended_at IS NULL) = (reason IS NULL))
);
CREATE INDEX ai_matches_game ON ai_matches (game_id, started_at);
CREATE INDEX ai_matches_player ON ai_matches (player_id);

CREATE TABLE ai_match_actions (
  match_id  text NOT NULL REFERENCES ai_matches (id),
  seq       integer NOT NULL CHECK (seq >= 0),
  seat      seat NOT NULL,
  kind      text NOT NULL,
  row       smallint NOT NULL,
  col       smallint NOT NULL,
  at_ms     integer NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (match_id, seq)
);

-- ---- 의견, 신고, 즐겨찾기, 운영 ----

CREATE TABLE comments (
  id           text PRIMARY KEY,
  game_id      text NOT NULL REFERENCES games (id),
  author_id    text NOT NULL,
  author_kind  text NOT NULL CHECK (author_kind IN ('member', 'guest', 'gone')),
  author_name  text,                              -- 쓸 때의 이름
  body         text,                              -- 쓴 사람이 지우거나 탈퇴하면 NULL
  moderation   text CHECK (moderation IN ('hidden', 'shown')),  -- 운영자 결정. NULL이면 신고 수로 정함
  created_at   timestamptz NOT NULL DEFAULT now(),
  updated_at   timestamptz NOT NULL DEFAULT now(),
  deleted_at   timestamptz                        -- 쓴 사람이 지움
);
CREATE INDEX comments_game ON comments (game_id, created_at);

-- 신고 (의견이나 게임). 악용을 막기 위해 탈퇴와 상관없이 남깁니다
CREATE TABLE reports (
  id           bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  game_id      text NOT NULL REFERENCES games (id),
  comment_id   text REFERENCES comments (id),     -- NULL이면 게임 신고
  reporter_id  text NOT NULL,
  reason       text NOT NULL CHECK (reason IN ('spam', 'abuse', 'adult', 'copyright', 'broken', 'other')),
  detail       text,
  created_at   timestamptz NOT NULL DEFAULT now(),
  updated_at   timestamptz NOT NULL DEFAULT now()
);
CREATE UNIQUE INDEX reports_once ON reports (game_id, coalesce(comment_id, ''), reporter_id);

-- 즐겨찾기. 별을 떼면 deleted_at, 다시 달면 deleted_at을 NULL로
CREATE TABLE stars (
  game_id     text NOT NULL REFERENCES games (id),
  account_id  text NOT NULL REFERENCES accounts (id),
  created_at  timestamptz NOT NULL DEFAULT now(),
  updated_at  timestamptz NOT NULL DEFAULT now(),
  deleted_at  timestamptz,
  PRIMARY KEY (game_id, account_id)
);

-- 운영자가 한 조치 하나 (admin.jsonl)
CREATE TABLE admin_actions (
  id          bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  admin_id    text NOT NULL REFERENCES accounts (id),
  action      text NOT NULL,
  game_id     text,
  comment_id  text,
  account_id  text,
  days        integer,
  note        text,
  created_at  timestamptz NOT NULL DEFAULT now(),
  updated_at  timestamptz NOT NULL DEFAULT now()
);

-- ---- 방문 통계 ----

-- 그날 온 사람 하나 (해시). 개인정보 처리방침대로 30일 뒤 실제로 지우고, BigQuery로 보내지 않습니다.
-- 리텐션은 서버(운영자 화면)가 이 표로 셉니다
CREATE TABLE visits (
  day         date NOT NULL,                      -- 한국 날짜
  visitor     text NOT NULL,                      -- 서버만 아는 키로 만든 해시
  member      boolean NOT NULL,
  country     country_code,
  created_at  timestamptz NOT NULL DEFAULT now(),
  updated_at  timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (day, visitor)
);

-- 끝난 날의 방문 수. 지우지 않고 남기며, BigQuery로는 이 표를 보냅니다
CREATE TABLE daily_visits (
  day          date PRIMARY KEY,
  visitors     integer NOT NULL,
  members      integer NOT NULL,
  mau          integer NOT NULL,
  mau_members  integer NOT NULL,
  countries    jsonb,                             -- {"KR": 10, "US": 1}. 나라를 세기 전의 날은 NULL
  created_at   timestamptz NOT NULL DEFAULT now(),
  updated_at   timestamptz NOT NULL DEFAULT now()
);

-- 날마다, 게임마다 AI 대국 수 (ai_matches 전의 날도 있는 운영 통계)
CREATE TABLE ai_daily (
  day         date NOT NULL,
  game_id     text NOT NULL REFERENCES games (id),
  plays       integer NOT NULL,
  ends        integer NOT NULL,
  wins        integer NOT NULL,
  draws       integer NOT NULL,
  created_at  timestamptz NOT NULL DEFAULT now(),
  updated_at  timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (day, game_id)
);

-- 모든 표: updated_at 트리거와, 바뀐 행만 가져갈 때 쓰는 updated_at 인덱스
DO $$
DECLARE t text;
BEGIN
  FOR t IN SELECT tablename FROM pg_tables WHERE schemaname = 'app' LOOP
    EXECUTE format('CREATE TRIGGER %I BEFORE UPDATE ON app.%I FOR EACH ROW EXECUTE FUNCTION app.set_updated_at()',
                   t || '_updated_at', t);
    EXECUTE format('CREATE INDEX %I ON app.%I (updated_at)', t || '_updated', t);
  END LOOP;
END $$;

-- ---- 역할 ----
-- boardmadang_app: Go 서버 (읽고 쓰기). boardmadang_etl: Airflow (읽기만, 보낼 표만)
-- 비밀번호는 여기 두지 않고, 설치할 때 ALTER ROLE ... PASSWORD로 정합니다
DO $$
BEGIN
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'boardmadang_app') THEN CREATE ROLE boardmadang_app LOGIN; END IF;
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'boardmadang_etl') THEN CREATE ROLE boardmadang_etl LOGIN; END IF;
END $$;
GRANT USAGE ON SCHEMA app TO boardmadang_app, boardmadang_etl;
GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA app TO boardmadang_app;
GRANT USAGE ON ALL SEQUENCES IN SCHEMA app TO boardmadang_app;
-- Airflow는 BigQuery로 보낼 표만 읽습니다. visits(방문 해시)는 빼고, accounts는 개인정보를 뺀 뷰로 읽습니다
GRANT SELECT ON game_releases, games, simulations, matches, match_players, match_actions, match_drops,
                ai_matches, ai_match_actions, comments, reports, stars, admin_actions, daily_visits, ai_daily
  TO boardmadang_etl;

-- Airflow가 읽는 계정: 로그인한 곳의 사용자 번호와 이름을 뺍니다
CREATE VIEW accounts_export AS
  SELECT id, provider, renamed_at, suspended_until, created_at, updated_at, deleted_at FROM accounts;
GRANT SELECT ON accounts_export TO boardmadang_etl;

COMMIT;
