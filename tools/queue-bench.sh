#!/bin/bash
# 单轮 NEMQueuedLayer 基准：N 节点点对点饱和 UDP 流量 + perf 计数。
# 用法：sudo env IMAGE=emane-srcprof-opt TAG=opt bash tools/queue-bench.sh 16
# 环境变量：IMAGE/TAG/MTU(9000)/DUR(20)/BW(30M)/OUT
#           TRACE_EVENTFD=1 时额外用 bpftrace 统计各 emane 进程 eventfd_write 次数
#           （trace 会引入额外开销，只用于事件计数，不用于 CPU 对比）
set -euo pipefail

N=${1:?usage: queue-bench.sh N}
IMAGE=${IMAGE:-emane-bundle}
TAG=${TAG:-$IMAGE}
MTU=${MTU:-9000}
DUR=${DUR:-20}
BW=${BW:-30M}
OTA_SHM=${OTA_SHM:-0}
# 限制实验容器使用的核（例如 "0-38" 把 cpu39 留给 sshd），空 = 不限制
NODE_CPUSET=${NODE_CPUSET:-}

REPO=$(cd "$(dirname "$0")/.." && pwd)
ROOT=$(dirname "$REPO")
USER_HOME=$(getent passwd "${SUDO_USER:-$(id -un)}" | cut -d: -f6)
export PATH="$USER_HOME/.local/bin:$PATH"
export PYTHONPATH="$REPO/src:$ROOT/letce2${PYTHONPATH:+:$PYTHONPATH}"

EXP=$ROOT/scale-run/n$N
OUT=${OUT:-$ROOT/queue-results/${TAG}-n${N}}
mkdir -p "$OUT"

(cd "$REPO/example/ieee80211abg-01" && letce2 docker stop >/dev/null 2>&1) || true
(cd "$EXP" && letce2 docker stop >/dev/null 2>&1) || true

[ -e "$ROOT/scale-run/templates" ] || ln -s "$REPO/example/templates" "$ROOT/scale-run/templates"
[ -e "$ROOT/scale-run/antenna-patterns" ] || ln -s "$REPO/example/antenna-patterns" "$ROOT/scale-run/antenna-patterns"

rm -rf "$EXP"
mkdir -p "$EXP"

python3 - "$REPO/example/ieee80211abg-01/experiment.cfg" "$EXP/experiment.cfg" "$N" "$MTU" "$IMAGE" "$OTA_SHM" "$NODE_CPUSET" <<'PY'
import os, sys, time
src, dst, n, mtu, image, ota_shm, cpuset = sys.argv[1], sys.argv[2], int(sys.argv[3]), sys.argv[4], sys.argv[5], sys.argv[6], sys.argv[7]
lines = open(src).read().splitlines()
out = []
for l in lines:
    if l.strip().startswith('[node-1:ieee80211abg]'):
        break
    if l.strip().startswith('@emane_image='):
        l = f'@emane_image={image}'
    out.append(l)
    if l.strip().startswith('@emane_image='):
        if ota_shm == '1':
            out.append('@ota_shm=1')
            out.append(f'@ota_shm_ns=run-{int(time.time() * 1000)}-{os.getpid()}')
        if cpuset:
            out.append(f'@node_cpuset={cpuset}')
    if mtu != '1500' and l.strip().startswith('@bridge.0.ipv4='):
        out.append(f'@bridge.0.mtu={mtu}')
out.append('')
for i in range(1, n + 1):
    out.append(f'[node-{i}:ieee80211abg]')
    out.append(f'@id={i}')
    out.append('')
open(dst, 'w').write('\n'.join(out) + '\n')
PY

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

if [ "$OTA_SHM" = "1" ]; then
  rm -f /dev/shm/emane_shm_mcast_* 2>/dev/null || true
fi

echo "=== [$TAG n=$N] build image=$IMAGE mtu=$MTU ==="
letce2 docker build >/dev/null
echo "=== [$TAG n=$N] start ==="
letce2 docker start >/dev/null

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
if [ "$ok" != 1 ]; then echo "ping FAILED"; letce2 docker stop || true; exit 1; fi
sleep 2

python3 "$REPO/tools/mtu_frag.py" "$N" | tee "$OUT/frag-before.txt"

for k in $(seq 1 $((N / 2))); do
  b=$((2 * k))
  docker exec -d letce2-node-${b}-biz iperf3 -s -p 5201 >/dev/null 2>&1
done
sleep 2

# iperf 运行时间比 perf 采样窗口长 3 秒，确保采样窗口完全落在稳态流量内。
pids=()
for k in $(seq 1 $((N / 2))); do
  a=$((2 * k - 1)); b=$((2 * k))
  (
    docker exec letce2-node-${a}-biz iperf3 -c 10.10.0.${b} -u -b "$BW" -t "$((DUR + 3))" -i 1 -J \
      > "$OUT/n${N}-p${a}-${b}.json" 2> "$OUT/n${N}-p${a}-${b}.err"
  ) &
  pids+=($!)
done

sleep 1
EMANE_PIDS=$(pgrep -d, -x emane || true)
if [ -z "$EMANE_PIDS" ]; then
  echo "no emane processes found" >&2
  letce2 docker stop >/dev/null || true
  exit 1
fi
PROCS=$(echo "$EMANE_PIDS" | awk -F, '{print NF}')

TRACE_EVENTFD=${TRACE_EVENTFD:-0}
if [ "$TRACE_EVENTFD" = "1" ]; then
  bpftrace -e 'kprobe:eventfd_write /comm == "emane" / { @eventfd_writes[pid] = count(); }
interval:s:'"$DUR"'{ exit(); }' > "$OUT/eventfd.txt" 2>&1 &
  BTPID=$!
fi
echo "perf sampling $PROCS emane procs for ${DUR}s"
perf stat -x, -p "$EMANE_PIDS" \
  -e task-clock,cycles,instructions \
  -- sleep "$DUR" > "$OUT/perf.err" 2> "$OUT/perf.csv" || true

if [ -n "${BTPID:-}" ]; then
  wait "$BTPID" || true
fi

for p in "${pids[@]}"; do wait "$p" || true; done

python3 "$REPO/tools/mtu_frag.py" "$N" | tee "$OUT/frag-after.txt"
letce2 docker stop >/dev/null || true

if [ "$OTA_SHM" = "1" ]; then
  rm -f /dev/shm/emane_shm_mcast_* 2>/dev/null || true
fi

echo "=== [$TAG n=$N] done ==="
python3 "$REPO/tools/bench-metrics.py" "$OUT" "$TAG" "$N" "$DUR" "$IMAGE" "$PROCS"
