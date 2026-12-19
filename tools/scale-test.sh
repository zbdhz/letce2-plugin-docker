#!/bin/bash
# 规模化时延构成测量（高流量 + CPU 核数限制）
# 用法：sudo env PYTHONPATH=... PATH=... bash scale-test.sh <N>
# 环境变量：CPUS=0-3 限制容器可用核；MEAS_CPUS=4-7 给 bpftrace 用；OUT=结果目录
set -euo pipefail

N=${1:?usage: scale-test.sh N}
REPO=$(cd "$(dirname "$0")/.." && pwd)
ROOT=$(dirname "$REPO")

RUN=$ROOT/scale-run
EXP=$RUN/n$N
OUT=${OUT:-$ROOT/scale-results-load}
CPUS=${CPUS:-0-3}
MEAS_CPUS=${MEAS_CPUS:-4-7}
PING_COUNT=${PING_COUNT:-5000}
PING_INTERVAL=${PING_INTERVAL:-0.004}
mkdir -p "$RUN" "$OUT"

# 模板与天线方向图通过符号链接共享，不污染仓库
[ -e "$RUN/templates" ] || ln -s "$REPO/example/templates" "$RUN/templates"
[ -e "$RUN/antenna-patterns" ] || ln -s "$REPO/example/antenna-patterns" "$RUN/antenna-patterns"

rm -rf "$EXP"
mkdir -p "$EXP"

# 1) 生成 experiment.cfg：保留模板与环境变量段，替换节点段为 node-1..node-N
python3 - "$REPO/example/ieee80211abg-01/experiment.cfg" "$EXP/experiment.cfg" "$N" <<'PY'
import sys
src, dst, n = sys.argv[1], sys.argv[2], int(sys.argv[3])
lines = open(src).read().splitlines()
out = []
for l in lines:
    if l.strip().startswith('[node-1:ieee80211abg]'):
        break
    out.append(l)
out.append('')
for i in range(1, n + 1):
    out.append(f'[node-{i}:ieee80211abg]')
    out.append(f'@id={i}')
    out.append('')
open(dst, 'w').write('\n'.join(out) + '\n')
PY

# 2) 生成 pathloss.eel：所有节点对 70 dB
python3 - "$EXP/pathloss.eel" "$N" <<'PY'
import sys
dst, n = sys.argv[1], int(sys.argv[2])
lines = []
for a in range(1, n + 1):
    for b in range(a + 1, n + 1):
        lines.append(f'0.0  nem:{a} pathloss nem:{b},70')
open(dst, 'w').write('\n'.join(lines) + '\n')
PY

cp "$REPO/example/ieee80211abg-01/letce2.cfg" "$EXP/letce2.cfg"

cd "$EXP"

echo "=== N=$N build ==="
letce2 docker build

echo "=== N=$N start ==="
letce2 docker start

# 3) 限制容器与宿主机服务的 CPU 核集合（N=24 时 48 个容器挤在 4 核上）
echo "=== N=$N cpuset -> $CPUS ==="
for c in $(docker ps --format '{{.Names}}' | grep '^letce2-'); do
  docker update --cpuset-cpus "$CPUS" "$c" >/dev/null
done
for f in persist/host/var/run/emaneeventservice.pid persist/host/var/run/otestpoint-broker.pid; do
  if [ -f "$f" ]; then
    taskset -a -pc "$CPUS" "$(cat "$f")" >/dev/null 2>&1 || true
  fi
done

echo "=== N=$N wait ping ==="
ok=0
for i in $(seq 1 90); do
  if docker exec letce2-node-1-biz ping -c 1 -W 2 10.10.0.2 >/dev/null 2>&1; then
    ok=1
    echo "ping ok after ${i} tries"
    break
  fi
  sleep 2
done
if [ "$ok" != 1 ]; then
  echo "ping FAILED for N=$N"
  letce2 docker stop || true
  exit 1
fi
sleep 3

echo "=== N=$N measure (high load, count=$PING_COUNT interval=$PING_INTERVAL) ==="
RAW="$OUT/n$N.raw"
PING="$OUT/n$N.ping"
timeout -s INT 34 taskset -c "$MEAS_CPUS" bpftrace "$REPO/tools/scale-breakdown.bt" > "$RAW" 2>&1 &
BPID=$!
sleep 4
docker exec letce2-node-1-biz ping -c "$PING_COUNT" -i "$PING_INTERVAL" 10.10.0.2 > "$PING" 2>&1 || true
wait "$BPID" || true

echo "samples: $(grep -c '^SAMPLE' "$RAW" || true)"
grep -E 'ALIVE|COUNT' "$RAW" | tail -3 || true
tail -2 "$PING" || true
echo "=== N=$N stop ==="
letce2 docker stop || true
echo "=== N=$N done ==="
