#!/bin/bash
# 交替 A/B 多轮基准，输出每组的均值/中位数/标准差，抑制宿主负载漂移。
# 用法：sudo env bash tools/queue-ab.sh N TAG1=IMAGE1 [TAG2=IMAGE2 ...]
# 环境变量：ROUNDS(3)/DUR(20)/BW(30M)/MTU(9000)
set -euo pipefail

N=${1:?usage: queue-ab.sh N TAG1=IMAGE1 [TAG2=IMAGE2 ...]}
shift
if [ "$#" -lt 1 ]; then echo "need at least one TAG=IMAGE spec" >&2; exit 2; fi

ROUNDS=${ROUNDS:-3}
DUR=${DUR:-20}
BW=${BW:-30M}
MTU=${MTU:-9000}
OTA_SHM=${OTA_SHM:-0}

REPO=$(cd "$(dirname "$0")/.." && pwd)
ROOT=$(dirname "$REPO")
USER_HOME=$(getent passwd "${SUDO_USER:-$USER}" | cut -d: -f6)
export PATH="$USER_HOME/.local/bin:$PATH"
export PYTHONPATH="$REPO/src:$ROOT/letce2${PYTHONPATH:+:$PYTHONPATH}"

ABOUT="$ROOT/queue-results/ab-n${N}"
mkdir -p "$ABOUT"
CSV="$ABOUT/results.csv"
HEADER='tag,image,n,dur,emane_procs,delivered_mbps,min_pair_mbps,max_pair_mbps,loss_pct,jitter_ms,emane_cpu_s,emane_cores,cycles,instructions'
echo "$HEADER" > "$CSV"

specs=("$@")
# OTA_SHM=1 时每个 TAG 可用 "tag=image:shm" 形式指定该轮是否启用共享内存 OTA
for r in $(seq 1 "$ROUNDS"); do
  order=("${specs[@]}")
  # 偶数轮反转顺序，抵消随时间变化的系统漂移
  if [ $((r % 2)) -eq 0 ]; then
    rev=()
    for ((i=${#order[@]}-1; i>=0; i--)); do rev+=("${order[i]}"); done
    order=("${rev[@]}")
  fi
  for spec in "${order[@]}"; do
    # "tag=image" 或 "tag=image:shm"（启用共享内存 OTA）
    tag=${spec%%=*}
    image=${spec#*=}
    if [[ "$image" == *:shm ]]; then
      image=${image%:shm}
      shm=1
    else
      shm=0
    fi
    run_tag="${tag}-r${r}"
    echo ">>> round $r/$ROUNDS tag=$tag image=$image ota_shm=$shm"
    OUT="$ROOT/queue-results/ab-n${N}/${run_tag}" \
      IMAGE="$image" TAG="$tag" MTU="$MTU" DUR="$DUR" BW="$BW" OTA_SHM="$shm" \
      bash "$REPO/tools/queue-bench.sh" "$N" | tee -a "$ABOUT/run.log" | tee "$ABOUT/last-run.log"
    row=$(tail -n 1 "$ABOUT/last-run.log")
    echo "$row" >> "$CSV"
  done
done

python3 - "$CSV" <<'PY'
import csv, statistics, sys
rows = list(csv.DictReader(open(sys.argv[1])))
by_tag = {}
for row in rows:
    by_tag.setdefault(row['tag'], []).append(row)
print(f"\n=== A/B summary ({sys.argv[1]}) ===")
for tag, rs in by_tag.items():
    def stat(key, scale=1.0):
        vals = [float(r[key]) * scale for r in rs]
        med = statistics.median(vals)
        sd = statistics.stdev(vals) if len(vals) > 1 else 0.0
        return f"{med:.3f}±{sd:.3f}"
    print(f"{tag:12s} rounds={len(rs)} delivered={stat('delivered_mbps')} Mbps "
          f"cpu={stat('emane_cores')} cores cycles={stat('cycles', 1e-9)} Gcyc "
          f"loss={stat('loss_pct')}%")
PY
