#!/bin/bash
# 点对点拓扑饱和带宽测试：
#   N 个节点组成 N/2 对（1↔2, 3↔4, ...），对间路损 150 dB 隔离，对内 70 dB
#   每对同时跑 iperf3 UDP 打流，测聚合饱和吞吐与每对吞吐
# 用法：sudo env ... bash bw-test.sh <N>
# 环境变量：CPUS=0-3 限制容器可用核（设为 none 不限）；BW=30M；DUR=15；OUT=结果目录
set -euo pipefail

N=${1:?usage: bw-test.sh N}
REPO=$(cd "$(dirname "$0")/.." && pwd)
ROOT=$(dirname "$REPO")

RUN=$ROOT/scale-run
EXP=$RUN/n$N
OUT=${OUT:-$ROOT/bw-results}
CPUS=${CPUS:-0-3}
BW=${BW:-30M}
DUR=${DUR:-15}
mkdir -p "$RUN" "$OUT"

[ -e "$RUN/templates" ] || ln -s "$REPO/example/templates" "$RUN/templates"
[ -e "$RUN/antenna-patterns" ] || ln -s "$REPO/example/antenna-patterns" "$RUN/antenna-patterns"

rm -rf "$EXP"
mkdir -p "$EXP"

# experiment.cfg：node-1..node-N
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

# pathloss.eel：点对点配对 1↔2, 3↔4, ...（70dB），跨对 150dB 隔离
python3 - "$EXP/pathloss.eel" "$N" <<'PY'
import sys
dst, n = sys.argv[1], int(sys.argv[2])
pairs = {(2 * k + 1, 2 * k + 2) for k in range(n // 2)}
lines = []
for a in range(1, n + 1):
    for b in range(a + 1, n + 1):
        db = 70 if (a, b) in pairs else 150
        lines.append(f'0.0  nem:{a} pathloss nem:{b},{db}')
open(dst, 'w').write('\n'.join(lines) + '\n')
PY

cp "$REPO/example/ieee80211abg-01/letce2.cfg" "$EXP/letce2.cfg"

cd "$EXP"

echo "=== N=$N build ==="
letce2 docker build

echo "=== N=$N start ==="
letce2 docker start

if [ "$CPUS" != "none" ]; then
  echo "=== N=$N cpuset -> $CPUS ==="
  for c in $(docker ps --format '{{.Names}}' | grep '^letce2-'); do
    docker update --cpuset-cpus "$CPUS" "$c" >/dev/null
  done
  for f in persist/host/var/run/emaneeventservice.pid persist/host/var/run/otestpoint-broker.pid; do
    [ -f "$f" ] && taskset -a -pc "$CPUS" "$(cat "$f")" >/dev/null 2>&1 || true
  done
fi

echo "=== N=$N wait all pairs ping ==="
ok=0
for i in $(seq 1 90); do
  all=1
  for k in $(seq 1 $((N / 2))); do
    a=$((2 * k - 1)); b=$((2 * k))
    if ! docker exec letce2-node-${a}-biz ping -c 1 -W 1 10.10.0.${b} >/dev/null 2>&1; then
      all=0; break
    fi
  done
  if [ "$all" = 1 ]; then ok=1; echo "all pairs ping ok after ${i} tries"; break; fi
  sleep 2
done
if [ "$ok" != 1 ]; then
  echo "ping FAILED for N=$N"
  letce2 docker stop || true
  exit 1
fi
sleep 2

echo "=== N=$N start iperf3 servers on even nodes ==="
for k in $(seq 1 $((N / 2))); do
  b=$((2 * k))
  docker exec -d letce2-node-${b}-biz iperf3 -s -p 5201 >/dev/null 2>&1
done
sleep 2

echo "=== N=$N run iperf3 clients (pairs=$((N/2)), bw=$BW, dur=${DUR}s) ==="
pids=()
for k in $(seq 1 $((N / 2))); do
  a=$((2 * k - 1)); b=$((2 * k))
  (
    docker exec letce2-node-${a}-biz iperf3 -c 10.10.0.${b} -u -b "$BW" -t "$DUR" -i 0 -J \
      > "$OUT/n${N}-p${a}-${b}.json" 2> "$OUT/n${N}-p${a}-${b}.err"
  ) &
  pids+=($!)
done
for pid in "${pids[@]}"; do wait "$pid" || true; done

echo "=== N=$N stop ==="
letce2 docker stop || true
echo "=== N=$N done ==="
