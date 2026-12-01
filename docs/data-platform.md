# 데이터 플랫폼 계획

상태: **계획** (2026년 12월 1일). 데이터 공부와 포트폴리오를 위해 운영 데이터를 행 DB → 열 지향 DB → 대시보드로 흐르게 합니다.

```
[운영 VM]                  [Airflow · Metabase: 내 PC Docker 또는 필요할 때 켜는 VM]              [GCP]
Go 서버 → PostgreSQL ──SSH 터널── 추출 (바뀐 행만) → Parquet → GCS ───────────→ BigQuery raw
                                      └ 이어서: dbt run · dbt test ─────────────────→ BigQuery staging / marts
                                                                                              ↓
                                                                               Metabase (marts만 읽음)
```

| 단계 | 도구 | 어디서 | 왜 |
|---|---|---|---|
| 운영 DB (행) | PostgreSQL 16 | 운영 VM (컨테이너) | 서버가 직접 읽고 쓰는 진짜 운영 DB |
| 추출 · 적재 | Airflow DAG (Python) | 내 PC Docker 또는 작은 VM | 데이터가 작아 Airbyte 없이 직접 짭니다. 바뀐 행만 가져가는 로직을 보여 줄 수 있습니다 |
| 열 지향 DB | BigQuery | GCP 서울 (`asia-northeast3`) | 이미 GCP를 쓰고, 무료 사용량 안에 들어갑니다 |
| 변환 | dbt (BigQuery 어댑터) | Airflow가 실행 | staging → marts, 테스트, 문서 |
| 대시보드 | Metabase | Airflow와 같은 곳 | marts만 읽기 전용으로 |

Airbyte는 쓰지 않습니다. 표가 20개 안팎이고 하루에 바뀌는 행이 수천 줄 수준이라 스크립트로 충분합니다.

## 지금 상태

- 서버는 아직 `DATA_DIR`의 파일(JSON, JSONL)에 씁니다 ([architecture.md](architecture.md), 패키지마다 맨 위 주석).
- 1단계 분석 도구 [`server/cmd/dbexport`](../server/cmd/dbexport)가 그 파일을 읽어 분석용 SQLite를 만듭니다 ([analysis/README.md](../analysis/README.md)).
- 2026-11-27부터 AI 대국은 판 전체, 온라인 대국은 나라와 연결 끊김까지 남깁니다 (PR #66).

## 1. PostgreSQL (운영 VM)

스키마 초안: [`pipeline/postgres/schema.sql`](../pipeline/postgres/schema.sql). PostgreSQL 16에서 시험했습니다.

- **원본을 담습니다**: 분석용으로 가공한 `dbexport`의 표와 달리 서버가 읽고 쓰는 모양입니다. 날짜, 대국 길이, "판 수에 세는 대국인지" 같은 계산은 dbt에서 합니다.
- **바뀐 행만 가져갈 수 있게**: 모든 표에 기본 키, `created_at`, `updated_at`(트리거가 자동으로 채움), `updated_at` 인덱스가 있습니다.
- **지우지 않고 표시**: `deleted_at`. 실제로 지우면 바뀐 행만 가져가는 방식에서는 지운 것이 BigQuery로 가지 않습니다.
- **탈퇴**: 계정은 `deleted_at`을 채우고 `name`, `provider_sub`를 지웁니다. 대국의 자리는 지금처럼 `gone-<자리>`로 바꾸고 이름과 나라를 지웁니다 (`updated_at`이 바뀌어 BigQuery에도 반영됨).
- **방문 해시(`visits`)**: 개인정보 처리방침대로 30일 뒤 실제로 지우고 BigQuery로 보내지 않습니다. 날마다의 수(`daily_visits`)만 보냅니다.
- **역할**: `boardmadang_app`(서버, 읽고 쓰기), `boardmadang_etl`(Airflow, 보낼 표만 읽기. 계정은 개인정보를 뺀 뷰 `accounts_export`로).
- **설치**: 운영 VM에 컨테이너로 올리고 포트는 `127.0.0.1`에만 엽니다. 데이터는 영구 디스크(`/var/lib/boardmadang`과 같은 디스크)에 두어 디스크 스냅샷으로 백업되게 하고, 날마다 `pg_dump`도 남깁니다.
- **메모리**: e2-small(2GB)에서 Go 서버와 Caddy 옆에 Postgres를 올리면 빠듯할 수 있습니다. `shared_buffers`를 작게(128MB) 시작하고, 모자라면 e2-medium(4GB)으로 올립니다.

### 서버를 Postgres로 옮기는 순서

한 번에 바꾸지 않고 저장소 하나씩 옮깁니다. 각 단계는 "파일과 Postgres에 같이 쓰기 → 비교 → Postgres에서 읽기 → 파일 쓰기 끄기" 순서입니다.

1. **기보와 AI 대국** (`internal/record`): 끝난 뒤 고치지 않는 데이터라 가장 쉽고, 분석에서 가장 중요합니다.
2. **방문 통계** (`internal/stats`): `visits`, `daily_visits`, `ai_daily`.
3. **의견, 신고, 즐겨찾기, 운영 기록**.
4. **계정** (`internal/account`): 로그인과 묶여 있어 마지막에.
5. **올린 게임** (`internal/upload`): 메타데이터만. 게임 코드 파일은 계속 디스크에 둡니다.

지금까지 쌓인 파일은 한 번에 옮기는 도구로 넣습니다. `dbexport`가 이미 파일을 다 읽으므로, 대상을 Postgres로 바꾼 명령을 만들면 됩니다.

### 가상 데이터 (AI끼리 대국)

데이터가 적은 동안 파이프라인과 대시보드를 채우려고 AI끼리 대국을 만들어 넣습니다.

- **넣는 곳**: 운영 DB가 아니라 **내 PC의 Postgres**(Docker)입니다. 같은 `schema.sql`을 씁니다.
  AI 대국은 하루 수만 판도 만들 수 있어서(10만 판 × 40수면 행동만 400만 줄), 운영 VM(e2-small, 디스크 10GB)에 넣으면 사이트가 느려집니다.
- **표시**: 묶음마다 `simulations`에 한 줄(게임, 자리마다 모델 · 난이도 · 탐색 횟수, 판 수)을 남깁니다. 그 묶음의 대국은 `matches.simulation_id`가 가리킵니다. NULL이면 진짜 대국입니다.
- **AI 자리**: `match_players.player_kind = 'bot'`, `player_id`는 `bot-0` · `bot-1`, `bot_model` · `bot_level` · `bot_sims`를 채웁니다. 이름과 나라는 없습니다.
- **가상 사용자**: AI끼리 판에는 중간에 나가거나 다시 오는 사람이 없어, 리텐션과 이탈 분석에는 맞지 않습니다.
  그런 대시보드까지 채우려면 사람이 오는 날, 그만두는 확률, 생각 시간을 무작위로 정하는 시뮬레이터를 위에 얹고, 그 판은 `ai_matches.simulation_id`로 표시합니다.
- **파이프라인**: 같은 DAG를 내 PC Postgres에 대고 돌려 BigQuery의 `sim_raw` 데이터셋으로 보냅니다. dbt는 `raw`와 `sim_raw`를 합쳐 `is_simulated` 칸을 붙이고, Metabase는 기본으로 진짜 데이터만 봅니다.
- **용도**: 게임 밸런스(선공 승률, 대국 길이, 첫 수 분포), 파이프라인 부하 시험, 대시보드 시연. 포트폴리오에서는 가상 데이터라고 밝혀 둡니다.

## 2. 추출 · 적재 (Airflow)

DAG 하나, 하루 한 번 (나중에 한 시간마다).

1. **표마다 바뀐 행 읽기**: `WHERE updated_at > :워터마크 AND updated_at <= :이번_실행_시각`. 워터마크는 Airflow Variable이나 BigQuery의 작은 표에 둡니다.
   위쪽 경계를 실행 시각으로 고정해야, 읽는 동안 들어온 행을 다음 실행에서 놓치지 않습니다.
2. **Parquet으로 GCS에**: `gs://<버킷>/raw/<표>/dt=<실행 날짜>/<실행 id>.parquet`.
3. **BigQuery 로드 작업**으로 `raw.<표>`에 덧붙입니다. 로드 작업은 무료이고, 행마다 넣는 스트리밍은 비용이 듭니다.
   raw에는 덮어쓰지 않고 계속 덧붙이며 `_loaded_at`, `_run_id` 칸을 더합니다. 같은 실행을 다시 돌려도 dbt가 중복을 걸러 안전합니다.
4. **워터마크 갱신** → **dbt run** → **dbt test**. 테스트가 실패하면 DAG가 실패하고 알립니다.

Postgres 접속은 SSH 터널로 합니다 (VM의 5432 포트를 밖에 열지 않음). Airflow의 공식 연산자(`PostgresToGCSOperator`, `GCSToBigQueryOperator`)로도 되지만, 워터마크와 재실행 처리를 직접 짠 Python 작업이 포트폴리오에서 설명할 거리가 많습니다.

## 3. BigQuery

- 데이터셋: `raw`(적재한 그대로), `staging`(정리), `marts`(대시보드용). 위치는 모두 `asia-northeast3`.
- 큰 표(`match_actions`, `ai_match_actions`, `ai_matches`)는 날짜로 파티션을 나누고 `game_id`로 클러스터링합니다.
- 서비스 계정은 용도마다: Airflow는 GCS 쓰기와 `raw` 쓰기와 dbt 실행, Metabase는 `marts` 읽기만.
- 비용: 저장 10GB와 쿼리 월 1TB까지 무료라 이 규모에서는 0원에 가깝습니다. 그래도 예산 알림(예: 월 5달러)을 걸어 둡니다.

## 4. dbt

```
models/
  staging/   stg_matches, stg_match_players, stg_match_actions, stg_ai_matches, stg_accounts, stg_games, …
             raw에서 표마다 (id 기준) updated_at이 가장 늦은 행만, 지운 행 처리, 형 변환
  marts/     아래 표
```

| mart | 내용 | 지금 있는 쿼리 |
|---|---|---|
| `fct_matches` | 대국 하나에 한 줄: 게임, 날짜(한국), 길이, 수, 결과, 판 수에 세는지 | `analysis/queries.sql` 2, 4~6번 |
| `fct_ai_matches` | AI 대국 하나에 한 줄: 난이도, 사람 결과, 끝까지 뒀는지, 그만둔 수 | 12, 16~19번 |
| `dim_games` | 게임 이름, 출처, 올린 사람, 지금 버전 | 3번 |
| `game_daily` | 날마다, 게임마다 판 수, 둔 사람, AI 판, 사람 승률 | 3, 12번 |
| `game_balance` | 게임·버전마다 선공 승률, 무승부 비율, 끝난 이유 | 4, 5, 13번 |
| `player_retention` | 처음 둔 날 묶음의 D1, D7, D30 (기보 기준, 기간 제한 없음) | 9번 |
| `daily_traffic` | DAU, MAU, 나라별 방문 | 1, 15번 |

- 테스트: 기본 키에 `unique` · `not_null`, 대국의 `game_id` → `dim_games`에 `relationships`, `winner`는 0 · 1, 끝난 이유는 정해진 값.
- `dbt docs generate`로 표와 칸 설명을 문서로 만듭니다 (포트폴리오에 그대로 씁니다).
- 개인정보: marts에는 이름과 계정 id를 두지 않습니다 (사람 단위가 필요한 표는 해시한 id).
- 가상 데이터: 모든 fct 표에 `is_simulated`, `simulation_id`를 둡니다. 운영 통계와 같은 기준의 mart는 진짜 대국만 셉니다.

## 5. Metabase

- `marts`만 읽는 서비스 계정으로 BigQuery에 연결합니다. 운영 Postgres에는 연결하지 않습니다.
- 대시보드 후보: 트래픽(DAU · MAU · 나라), 게임별 인기와 밸런스, AI 대국(난이도별 사람 승률, 그만두는 지점), 리텐션.
- 공개 링크는 만들지 않고, 포트폴리오에는 스크린샷과 dbt 문서를 씁니다.

## 개인정보 처리방침과 맞추기

- **맡기는 곳**: "서버와 데이터는 Google Cloud(서울 리전)"라고 적혀 있습니다. BigQuery와 GCS를 서울 리전에 두면 그 안입니다.
- **쓰는 곳**: 지금 문구는 운영 통계와 이용 분석입니다. 이 계획은 그 안입니다.
  기보를 AI 학습에 쓰려면 사용 목적을 먼저 더하고 시행일을 바꿉니다.
- **보내지 않는 것**: 로그인한 곳의 사용자 번호(`provider_sub`), 이름 기록(`account_names`), 방문 해시(`visits`).
- **탈퇴**: Postgres에서 지운 개인정보가 다음 실행 때 raw에 새 행으로 들어가고, staging은 최신 행만 쓰므로 반영됩니다.
  다만 raw에는 옛 행이 남습니다. raw 표에 보관 기간(예: 파티션 만료 90일)을 두거나, 탈퇴한 id의 옛 행을 지우는 작업을 DAG에 더합니다.

## 진행 순서

- [ ] Postgres 스키마 확정 (`pipeline/postgres/schema.sql` 초안 검토)
- [ ] 운영 VM에 Postgres 올리기 (`deploy/startup.sh`에 컨테이너 추가, 비밀번호는 Secret Manager), 날마다 `pg_dump`
- [ ] 지금까지의 파일을 Postgres에 한 번에 넣는 명령 (`dbexport`를 바탕으로)
- [ ] 서버가 Postgres에 쓰게 바꾸기: 기보와 AI 대국부터 (위 순서)
- [ ] GCP: GCS 버킷, BigQuery 데이터셋 셋, 서비스 계정, 예산 알림
- [ ] Airflow: 내 PC Docker Compose, SSH 터널, 추출 · 적재 DAG
- [ ] dbt 프로젝트: staging, marts, 테스트, 문서
- [ ] Metabase: 연결과 대시보드
- [ ] 가상 데이터: 내 PC Postgres, AI끼리 대국을 만들어 넣는 명령(`trainer/`의 AI를 씀), `simulations` 기록, `sim_raw`로 보내기
- [ ] (나중에) 사람 기보로 AI 다시 학습: dbt로 "AI가 진 국면" mart → Airflow가 학습 도구(`trainer/`)에 넘김

## 폴더

```
pipeline/
  postgres/schema.sql   운영 DB 스키마 (초안)
  airflow/              DAG (예정)
  dbt/                  dbt 프로젝트 (예정)
```
