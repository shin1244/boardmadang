# 부하 시험

대전 서버가 동시 접속을 얼마나 버티는지 [k6](https://k6.io)로 잽니다.
가상 사용자 하나가 브라우저 하나처럼 게스트 쿠키를 받고, 로비(`/api/games`)를 열고, 웹소켓으로 빠른 매칭을 해서 끝까지 한 판을 둡니다.
서버는 규칙을 모르므로([docs/protocol.md](../docs/protocol.md#웹소켓)) 상태 해시는 순번으로 만들어 보냅니다. 서버가 하는 일(매칭, 중계, 해시 대조, 시계, 기보 저장)은 실제 대국과 같습니다.

| 파일 | 내용 |
|---|---|
| [`match.js`](match.js) | k6 시나리오. 환경변수는 파일 맨 위에 있습니다 |
| [`vm-startup.sh`](vm-startup.sh) | 시험용 임시 VM의 시작 스크립트. 운영과 같은 이미지와 Caddy(HTTPS)를 빈 데이터로 띄우고 CPU, 메모리를 기록합니다 |

## 돌리기

내 컴퓨터의 개발 서버로 스크립트만 확인할 때:

```bash
cd server && PORT=8091 DATA_DIR=/tmp/lt-data go run ./cmd/server
```

```bash
k6 run -e BASE=http://localhost:8091 -e VUS=20 -e RAMP_S=5 -e HOLD_S=40 loadtest/match.js
```

운영 서버에는 걸지 않습니다. 가짜 대국이 기보로 영구히 남아 로비 인기순과 통계가 섞이고, 서버가 느려지면 이용자의 대국이 끊깁니다.
대신 운영과 같은 기종의 임시 VM을 띄워 시험하고 지웁니다. `<이미지>`는 운영 VM의 메타데이터 `bm-image`, `<내 IP>`는 k6를 돌릴 컴퓨터의 공인 IP입니다.

```bash
gcloud compute firewall-rules create bm-loadtest --project boardmadang --allow tcp:443 --source-ranges <내 IP>/32 --target-tags bm-loadtest
```

```bash
gcloud compute instances create bm-loadtest --project boardmadang --zone asia-northeast3-a --machine-type e2-medium --image-family debian-12 --image-project debian-cloud --boot-disk-size 10GB --tags bm-loadtest --service-account boardmadang-vm@boardmadang.iam.gserviceaccount.com --scopes cloud-platform --metadata bm-image=<이미지> --metadata-from-file startup-script=loadtest/vm-startup.sh
```

1분쯤 뒤 `https://<VM IP>/healthz`가 `ok`이면 단계마다 돌립니다. 인증서가 자체 서명이라 `INSECURE=1`을 줍니다.

```bash
k6 run -e BASE=https://<VM IP> -e INSECURE=1 -e VUS=1000 -e RAMP_S=60 -e HOLD_S=120 loadtest/match.js
```

서버 쪽 기록은 VM의 `/var/log/bm-vmstat.log`(VM 전체 CPU)와 `/var/log/bm-monitor.log`(연결 수, 남은 메모리, 컨테이너별 CPU와 메모리)에 있습니다. 끝나면 꼭 지웁니다.

```bash
gcloud compute instances delete bm-loadtest --project boardmadang --zone asia-northeast3-a --quiet
```

```bash
gcloud compute firewall-rules delete bm-loadtest --project boardmadang --quiet
```

## 결과 (2026-12-03, 이미지 `f9e19559ca0f`)

e2-medium(vCPU 2, 메모리 4GB, 서울) 한 대에 Caddy와 서버. k6는 서울의 집 컴퓨터 한 대에서 돌렸고, 그 사이 왕복은 5ms 안팎입니다.
틱택토 9수, 수마다 평균 2초 생각(사람보다 빠름), 타이머 10분, 연결 하나를 평균 90초 쓰고 다시 붙습니다.
단계마다 60초 동안 늘리고 120초 유지했습니다(4000명은 180초). 아래 서버 수치는 유지 구간입니다.

| 동시 접속 | 연결 | 끝난 판 | 수 왕복 p50 / p95 / p99 | HTTP p95 | VM CPU 평균 (최대) | 서버 / Caddy 메모리 | 실패 |
|---:|---:|---:|---|---:|---|---|---|
| 500 | 1,000 | 초당 11 | 5 / 7 / 8 ms | 8 ms | 15% (20%) | 89 / 187 MiB | 0 |
| 1,000 | 2,000 | 초당 22 | 5 / 7 / 9 ms | 8 ms | 27% (31%) | 123 / 394 MiB | 0 |
| 2,000 | 4,000 | 초당 43 | 5 / 7 / 11 ms | 9 ms | 44% (51%) | 193 / 770 MiB | 0 |
| 3,000 | 6,000 | 초당 64 | 5 / 8 / 10 ms | 9 ms | 59% (68%) | 320 / 1,115 MiB | 0 |
| 4,000 | 8,000 | 초당 85 | 6 / 406 / 1,102 ms | 476 ms | 83% (100%) | 453 / 1,455 MiB | 웹소켓 1 |
| 5,000 | 10,000 | 초당 96 | 7 / 581 / 721 ms | 509 ms | 90% 안팎 (100%) | 573 / 2,045 MiB | 0 |

- 수 왕복은 내 `action`을 보내고 서버가 돌려준 내 `relay`를 받기까지입니다. 결과로 끝나지 않은 판(`desync`, `left` 등)은 모든 단계를 합쳐 7번 나왔습니다. 이유는 남기지 않았고, 단계를 끝내며 가상 사용자를 멈출 때 끊긴 판으로 짐작합니다.
- **3,000명까지는 여유입니다.** 지연이 500명일 때와 같고 실패가 없습니다.
- **4,000명부터 CPU가 바닥납니다** (유휴 0%). 서버(Go)와 Caddy가 CPU를 반씩 씁니다. 지연의 꼬리가 1초 안팎으로 늘지만 오류는 거의 없이 느려지기만 합니다.
- **5,000명에서 남은 메모리가 730MB**까지 줄었습니다. 메모리는 대부분 Caddy가 씁니다(연결 하나에 0.2MB쯤). 이 추세면 6,000명 언저리에서 메모리가 바닥납니다.
- CPU 스틸은 끝까지 0%였습니다. 다만 e2-medium의 기본 성능은 vCPU 1개(전체의 50%)이고 그 위는 쌓아 둔 크레딧으로 잠깐 쓰는 것이라, 몇 시간씩 이어지는 부하라면 VM CPU 50% 언저리(2,000~2,500명)를 실제 한계로 봅니다.
- 실제 사람은 이보다 천천히 두므로 같은 접속 수에서 메시지가 더 적습니다. 연결당 메모리는 그대로라 메모리 한계는 비슷합니다.
- 시험 동안 기보가 7만 4천 판, 430MB 쌓였습니다.

### 고칠 만한 곳

- `/api/games`는 부를 때마다 게임 폴더를 다시 읽고 코드를 SHA-256으로 해시합니다([site.go](../server/internal/site/site.go)의 `Games`). 이 시험에서는 병목이 아니었지만 게임이 늘수록 로비 한 번의 비용이 커집니다.
- CPU와 메모리를 Caddy가 서버만큼 씁니다. 더 버텨야 하면 먼저 기종을 키우고(e2-standard-2), 그다음 TLS를 앞단(부하 분산기)으로 옮기는 것을 봅니다.
