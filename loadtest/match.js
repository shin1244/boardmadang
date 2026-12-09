// 보드마당 대전 서버 부하 시험 (k6). 가상 사용자 하나가 브라우저 하나처럼 움직입니다.
//
//   1. GET /api/me로 게스트 쿠키를 받고 GET /api/games로 로비를 엽니다
//   2. /ws에 붙어 빠른 매칭(join)으로 다른 가상 사용자와 만납니다
//   3. 브라우저와 같은 순서로 hash, action, result를 보내 한 판을 끝냅니다 (서버는 규칙을 모르니 해시는 순번으로 만듭니다)
//   4. 끝나면 같은 연결로 다시 join합니다. SESSION_S초쯤 지나면 연결을 닫고 처음부터 다시 합니다
//
// 실행: k6 run -e BASE=http://localhost:8080 -e VUS=100 loadtest/match.js
// 환경변수 (모두 생략 가능)
//   BASE       서버 주소 (http:// 또는 https://)
//   VUS        동시 접속자 수. RAMP_S초 동안 늘리고 HOLD_S초 동안 유지합니다
//   RAMP_S, HOLD_S
//   THINK_MS   한 수를 두기 전에 생각하는 평균 시간 (0.5~1.5배로 흔듭니다)
//   MOVES      한 판의 수 (틱택토는 최대 9)
//   SESSION_S  연결 하나를 유지하는 평균 시간
//   INSECURE   1이면 TLS 인증서를 확인하지 않습니다 (시험 VM의 자체 서명 인증서)
import http from 'k6/http';
import { WebSocket } from 'k6/websockets';
import { setTimeout, clearTimeout } from 'k6/timers';
import { Counter, Rate, Trend } from 'k6/metrics';

const BASE = (__ENV.BASE || 'http://localhost:8080').replace(/\/$/, '');
const WS_URL = BASE.replace(/^http/, 'ws') + '/ws';
const GAME = __ENV.GAME || 'tictactoe';
const VUS = Number(__ENV.VUS || 10);
const RAMP_S = Number(__ENV.RAMP_S || 30);
const HOLD_S = Number(__ENV.HOLD_S || 120);
const THINK_MS = Number(__ENV.THINK_MS || 2000);
const MOVES = Number(__ENV.MOVES || 9);
const SESSION_S = Number(__ENV.SESSION_S || 90);

export const options = {
  insecureSkipTLSVerify: __ENV.INSECURE === '1',
  scenarios: {
    players: {
      executor: 'ramping-vus',
      startVUs: 0,
      stages: [
        { duration: `${RAMP_S}s`, target: VUS },
        { duration: `${HOLD_S}s`, target: VUS },
      ],
      gracefulRampDown: '5s',
      gracefulStop: '5s',
    },
  },
  summaryTrendStats: ['avg', 'p(50)', 'p(90)', 'p(95)', 'p(99)', 'max'],
};

const matchWait = new Trend('bm_match_wait', true); // join → matched
const relayRtt = new Trend('bm_relay_rtt', true); // 내 action → 서버가 돌려준 내 relay
const endWait = new Trend('bm_end_wait', true); // result → ended
const gamesDone = new Counter('bm_games');
const badEnds = new Counter('bm_bad_ends'); // result가 아닌 끝 (desync, left, timeout 등)
const serverErrors = new Counter('bm_server_errors'); // 서버가 보낸 error 메시지
const wsFailed = new Rate('bm_ws_failed'); // 웹소켓을 열지 못한 비율
const httpFailed = new Rate('bm_http_failed');

export default function () {
  const me = http.get(`${BASE}/api/me`, { tags: { name: '/api/me' } });
  const lobby = http.get(`${BASE}/api/games`, { tags: { name: '/api/games' } });
  httpFailed.add(me.status !== 200);
  httpFailed.add(lobby.status !== 200);
  const jar = me.cookies.bm_session;
  if (me.status !== 200 || !jar || !jar.length) {
    wsFailed.add(true);
    return;
  }

  const ws = new WebSocket(WS_URL, null, { headers: { Cookie: `bm_session=${jar[0].value}` } });
  const deadline = Date.now() + SESSION_S * 1000 * (0.75 + Math.random() * 0.5);
  let opened = false;
  let player = -1;
  let joinedAt = 0;
  let sentAt = 0;
  let resultAt = 0;
  let moveTimer = null;
  // 서버가 멈춰 아무것도 오지 않아도 반복이 끝나게 합니다
  const watchdog = setTimeout(() => ws.close(), (SESSION_S * 2 + 60) * 1000);

  const send = (m) => ws.send(JSON.stringify(m));
  const join = () => {
    joinedAt = Date.now();
    send({ type: 'join', game: GAME, minutes: 10, version: '' });
  };
  const move = (seq) => {
    moveTimer = setTimeout(() => {
      moveTimer = null;
      sentAt = Date.now();
      const n = seq + 1;
      send({ type: 'action', action: { kind: 'click', row: Math.floor(n / 3) % 3, col: n % 3 } });
    }, THINK_MS * (0.5 + Math.random()));
  };

  ws.onopen = () => {
    opened = true;
    wsFailed.add(false);
    join();
  };
  ws.onmessage = (e) => {
    const m = JSON.parse(e.data);
    switch (m.type) {
      case 'matched':
        matchWait.add(Date.now() - joinedAt);
        player = m.player;
        send({ type: 'hash', seq: -1, hash: 'start', turn: 0 });
        if (player === 0) move(-1);
        break;
      case 'relay': {
        const seq = m.seq;
        if (m.player === player && sentAt) {
          relayRtt.add(Date.now() - sentAt);
          sentAt = 0;
        }
        const over = seq + 1 >= MOVES;
        send({ type: 'hash', seq, hash: `h${seq}`, turn: over ? null : (seq + 1) % 2 });
        if (over) {
          resultAt = Date.now();
          send({ type: 'result', winner: 0, reason: 'load test' });
        } else if ((seq + 1) % 2 === player) {
          move(seq);
        }
        break;
      }
      case 'ended':
        if (resultAt) endWait.add(Date.now() - resultAt);
        resultAt = 0;
        gamesDone.add(1);
        if (m.reason !== 'result') badEnds.add(1, { reason: m.reason });
        player = -1;
        if (Date.now() < deadline) join();
        else ws.close();
        break;
      case 'error':
        serverErrors.add(1, { message: m.message });
        break;
    }
  };
  ws.onerror = () => {
    if (!opened) wsFailed.add(true);
  };
  ws.onclose = () => {
    if (moveTimer) clearTimeout(moveTimer);
    clearTimeout(watchdog);
  };
}
