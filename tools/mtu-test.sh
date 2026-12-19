#!/bin/bash
# MTU 对照实验：默认 1500 vs jumbo 9000（OTA docker 网络 ota1）
# 用法：sudo env PATH=... PYTHONPATH=... bash mtu-test.sh <MTU> [N]
set -euo pipefail

MTU=${1:?usage: mtu-test.sh <1500|9000> [N]}
N=${2:-16}
TAG=mtu${MTU}
REPO=$(cd "$(dirname "$0")/.." && pwd)
ROOT=$(dirname "$REPO")
EXP=$ROOT/scale-run/n$N
OUT=${OUT:-$ROOT/mtu-results/mtu${MTU}-n$N}
mkdir -p "$OUT"

(cd "$REPO/example/ieee80211abg-01" && letce2 docker stop >/dev/null 2>&1) || true
(cd "$EXP" && letce2 docker stop >/dev/null 2>&1) || true

[ -e "$ROOT/scale-run/templates" ] || ln -s "$REPO/example/templates" "$ROOT/scale-run/templates"
[ -e "$ROOT/scale-run/antenna-patterns" ] || ln -s "$REPO/example/antenna-patterns" "$ROOT/scale-run/antenna-patterns"

rm -rf "$EXP"
mkdir -p "$EXP"

python3 - "$REPO/example/ieee80211abg-01/experiment.cfg" "$EXP/experiment.cfg" "$N" "$MTU" <<'PY'
import sys
src, dst, n, mtu = sys.argv[1], sys.argv[2], int(sys.argv[3]), sys.argv[4]
lines = open(src).read().splitlines()
out = []
for l in lines:
    if l.strip().startswith('[node-1:ieee80211abg]'):
        break
    out.append(l)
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

echo "=== [$TAG] build ==="
letce2 docker build
if [ "$MTU" != "1500" ]; then
  echo "=== [$TAG] compose network mtu ==="
  grep -n 'com.docker.network.driver.mtu' host/docker-compose.yml
fi

echo "=== [$TAG] start ==="
letce2 docker start

echo "=== [$TAG] wait all pairs ping ==="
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
  echo "ping FAILED"
  letce2 docker stop || true
  exit 1
fi
sleep 2

echo "=== [$TAG] backchan0 MTU (node-1) ==="
docker exec letce2-node-1 cat /sys/class/net/backchan0/mtu | tee "$OUT/backchan0-mtu.txt"

echo "=== [$TAG] IP frag counters BEFORE ==="
python3 "$REPO/tools/mtu_frag.py" "$N" | tee "$OUT/frag-before.txt"

for k in $(seq 1 $((N / 2))); do
  b=$((2 * k))
  docker exec -d letce2-node-${b}-biz iperf3 -s -p 5201 >/dev/null 2>&1
done
sleep 2

echo "=== [$TAG] run iperf3 (pairs=$((N/2)), bw=30M, dur=15s) + CPU sampler ==="
python3 "$REPO/tools/cpu_sampler.py" 12 > "$OUT/cpu.txt" 2>&1 &
CPUPID=$!
pids=()
for k in $(seq 1 $((N / 2))); do
  a=$((2 * k - 1)); b=$((2 * k))
  (
    docker exec letce2-node-${a}-biz iperf3 -c 10.10.0.${b} -u -b 30M -t 15 -i 0 -J \
      > "$OUT/n${N}-p${a}-${b}.json" 2> "$OUT/n${N}-p${a}-${b}.err"
  ) &
  pids+=($!)
done
for p in "${pids[@]}"; do wait "$p" || true; done
wait "$CPUPID" || true

echo "=== [$TAG] IP frag counters AFTER ==="
python3 "$REPO/tools/mtu_frag.py" "$N" | tee "$OUT/frag-after.txt"

echo "=== [$TAG] stop ==="
letce2 docker stop || true
echo "=== [$TAG] done ==="
