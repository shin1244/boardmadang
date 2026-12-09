#!/bin/bash
# 부하 시험용 임시 VM의 시작 스크립트 (loadtest/README.md). 운영(deploy/startup.sh)과 같은 이미지, 같은 Caddy 앞단을 빈 데이터로 띄웁니다.
# 다른 점: 비밀값은 임시로 만들고, 인증서는 Caddy 자체 CA(tls internal)로 외부 IP에 발급합니다.
set -euo pipefail

meta() { curl -sf -H 'Metadata-Flavor: Google' "http://metadata.google.internal/computeMetadata/v1/$1"; }
IMAGE=$(meta instance/attributes/bm-image)
IP=$(meta instance/network-interfaces/0/access-configs/0/external-ip)
CONF=/etc/boardmadang
DATA=/var/lib/boardmadang

command -v docker >/dev/null || { apt-get update; apt-get install -y docker.io; }

install -d -m 700 "$CONF"
install -d -o 65532 -g 65532 "$DATA"
echo "SESSION_SECRET=$(head -c 48 /dev/urandom | base64 | tr -d '\n')" >"$CONF/env"
echo "PUBLIC_URL=https://$IP" >>"$CONF/env"
chmod 600 "$CONF/env"

cat >"$CONF/Caddyfile" <<EOF
{
	default_sni $IP
}
https://$IP {
	tls internal
	encode zstd gzip
	reverse_proxy app:8080
}
EOF

docker network inspect bm >/dev/null 2>&1 || docker network create bm
gcloud auth print-access-token | docker login -u oauth2accesstoken --password-stdin "https://${IMAGE%%/*}"
docker pull "$IMAGE"
docker rm -f app caddy >/dev/null 2>&1 || true
docker run -d --name app --network bm --restart unless-stopped \
  --env-file "$CONF/env" -v "$DATA:/data" -p 127.0.0.1:8080:8080 \
  --log-opt max-size=10m --log-opt max-file=5 "$IMAGE"
docker run -d --name caddy --network bm --restart unless-stopped \
  -p 443:443 -v "$CONF/Caddyfile:/etc/caddy/Caddyfile:ro" \
  --log-opt max-size=10m --log-opt max-file=5 caddy:2.10

# 기록: /var/log/bm-vmstat.log는 5초마다 VM 전체 CPU(us, sy, id, st 칸), /var/log/bm-monitor.log는 몇 초마다
# 443의 연결 수, 남은 메모리, 누적 스틸(/proc/stat), 컨테이너별 CPU와 메모리입니다 (docker stats의 CPU는 코어 하나가 100%).
# 모니터는 파일로 둡니다. systemd-run의 명령줄에 쓰면 systemd가 ${...}를 자기 변수로 바꿔 버립니다.
cat >/usr/local/bin/bm-monitor <<'EOF'
#!/bin/bash
while true; do
  pid=$(docker inspect -f '{{.State.Pid}}' caddy)
  conns=$(nsenter -t "$pid" -n ss -Htn state established '( sport = :443 )' | wc -l)
  avail=$(awk '/MemAvailable/{print int($2/1024)}' /proc/meminfo)
  steal=$(awk '/^cpu /{print $9}' /proc/stat)
  echo "$(date +%s) conns=$conns avail=${avail}MB steal=$steal $(docker stats --no-stream --format '{{.Name}}={{.CPUPerc}},{{.MemUsage}}' | tr '\n' ' ')"
  sleep 3
done
EOF
chmod +x /usr/local/bin/bm-monitor
systemctl stop bm-vmstat bm-monitor >/dev/null 2>&1 || true
systemd-run --unit=bm-vmstat bash -c 'vmstat -t -n 5 >>/var/log/bm-vmstat.log'
systemd-run --unit=bm-monitor bash -c '/usr/local/bin/bm-monitor >>/var/log/bm-monitor.log'
echo "부하 시험 VM 준비 끝: https://$IP"
