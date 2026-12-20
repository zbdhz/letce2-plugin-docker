# NEMQueuedLayer 入队与唤醒路径优化

本文记录对 EMANE `NEMQueuedLayer` 入队/唤醒热路径的源码优化、度量方法稳定化以及优化前后的 A/B 对照结果。

## 1. 背景与目标

前期火焰图（见 [performance-bottleneck.md](performance-bottleneck.md) 第 3.4 节）显示，N=16 饱和流量下 `NEMQueuedLayer::processWorkQueue` inclusive 占比 23.84%，是最大的用户态热点；同时 `malloc + cfree + operator new` 和 `pthread_mutex_lock/unlock` 合计约 8%。

优化目标：**只降低 `NEMQueuedLayer` 单包处理的常量开销**，不改变共享信道语义（所有同信道 NEM 仍然接收并处理每一帧 OTA 报文，不拆组播组、不改频率、不跳过路损/SNR 判定）。

优化提交：

- 仓库：`zbdhz/emane`
- 分支：`perf/nemqueuedlayer-enqueue-wakeup`
- 提交：`decbea5 perf: optimize NEMQueuedLayer enqueue and wakeup path`

## 2. 代码改动

涉及文件：`src/libemane/nemqueuedlayer.h`、`src/libemane/nemqueuedlayer.cc`。

### 2.1 eventfd 唤醒合并与 worker 批量排空

- 增加 `std::atomic<bool> bNotified_`：生产者入队后只有在 worker 睡眠（`bNotified_ == false`）时才执行一次 `eventfd` 写入，避免每个包都触发 `write` 系统调用。
- worker 在锁内交换队列，`bNotified_` 仅在观察到队列为空时复位（同一把互斥锁保护），保证不丢唤醒。
- worker 唤醒后连续处理排队批次，不再每个批次都走一次 `epoll_wait/read`；连续处理 32 个批次后主动让出回 `epoll_wait`，避免持续积压时饿死已注册的 fd 回调。
- 批次回调在锁外 `workQueue_.clear()` 析构，缩短队列锁持有时间。

### 2.2 队列容器与回调对象优化

- 处理队列由 `std::deque` 改为 `std::vector`，并新增 `workQueue_` 做 ping-pong 缓冲，复用容量，消除每批次的节点分配。
- 新增 128 字节内联存储的 `QCallback`（带 `static_assert` 检查大小/对齐），替代 `std::function` 的类型擦除，消除每包一次堆分配与间接调用开销。
- `enqueue_i` 改为模板，在 `vector` 中原位 `emplace_back`，避免临时回调对象的 move/destroy。
- `process*` 入队回调由 `std::bind` 改为直接捕获的 lambda，并将 `handleProcess*` 参数改为 `const &`，去掉调用时的二次拷贝。

关键位置：

| 位置 | 说明 |
|---|---|
| `nemqueuedlayer.h:130` | `QCallback` 内联回调封装 |
| `nemqueuedlayer.h:314` | 模板化 `enqueue_i` + 原地构造 |
| `nemqueuedlayer.cc:203` | `notify_i` 唤醒封装 |
| `nemqueuedlayer.cc:283` | `processWorkQueue` 批量排空与分批让出 |

## 3. 度量方法稳定化

### 3.1 早期采样的问题

早期使用 `/proc` CPU tick 采样 + 12s 窗口，宿主机存在其他后台负载且 CPU 处于 `schedutil` 调频，单次采样波动约 ±5%，无法可靠区分 2%~3% 的优化收益。

### 3.2 稳定化后的方案

新增工具：

- `tools/queue-bench.sh`：单轮基准。N 节点点对点拓扑（对内 70 dB，跨对 150 dB），MTU 9000，每对 `iperf3 -u -b 30M`；对全部 emane 进程执行 `perf stat -p <pids> -e task-clock,cycles,instructions` 采样。
- `tools/queue-ab.sh`：多轮交替 A/B。奇数轮按参数顺序、偶数轮反转顺序执行，输出组内中位数 ± 标准差，抵消宿主负载随时间漂移。
- `tools/bench-metrics.py`：解析 perf 与 iperf3 结果，生成 `metrics.json` 和 CSV 行。

稳定性关键点：

1. iperf 运行时间为 `DUR + 3` 秒，perf 采样窗口为中间的 `DUR` 秒，确保采样完全落在稳态流量内。
2. 同时使用 `task-clock`（等价 CPU 核数 `CPU-s / DUR`）和不随调频变化的 `cycles` 两个指标。
3. A/B 交替执行并多轮统计，使用中位数与标准差而非单次值。
4. 可选 `TRACE_EVENTFD=1` 使用 `bpftrace` kprobe `eventfd_write` 统计各 emane 进程 eventfd 写入次数；trace 本身有额外开销，只用于事件计数，不用于 CPU 对比。

## 4. 优化前后对比（40 核不限核，MTU 9000，每对目标 30 Mbps）

说明：由于宿主机存在其他后台负载，本轮绝对交付吞吐（约 128.6 / 189.0 Mbps）低于早期 40 核基线（132.1 / 193.2 Mbps）；A/B 交替在同一时间窗口内对照，差值用于评估优化本身。

### 4.1 N=16（8 对，3 轮交替，perf 采样 20s）

| 指标 | base (`emane-srcprof-base`) | opt (`emane-srcprof-opt`) | 变化 |
|---|---:|---:|---:|
| 聚合交付 | 128.588 ± 0.175 Mbps | 128.806 ± 0.254 Mbps | +0.17% |
| 平均丢包率 | 46.420 ± 0.073% | 46.329 ± 0.106% | 持平 |
| emane CPU | 9.270 ± 0.064 cores | 8.856 ± 0.069 cores | **-4.47%** |
| emane cycles | 460.262 ± 3.487 Gcyc | 438.308 ± 3.411 Gcyc | **-4.77%** |

### 4.2 N=24（12 对，2 轮交替，perf 采样 20s）

| 指标 | base | opt | 变化 |
|---|---:|---:|---:|
| 聚合交付 | 189.007 ± 0.168 Mbps | 189.776 ± 0.194 Mbps | +0.41% |
| 平均丢包率 | 47.496 ± 0.047% | 47.282 ± 0.054% | 持平 |
| emane CPU | 18.663 ± 0.052 cores | 17.947 ± 0.053 cores | **-3.84%** |
| emane cycles | 936.030 ± 2.383 Gcyc | 898.209 ± 2.541 Gcyc | **-4.04%** |

各轮标准差：CPU 相对标准差 ≤ 0.8%（N=16）和 ≤ 0.3%（N=24），相比早期 ±5% 的噪声已能稳定分辨约 4% 的优化。

### 4.3 正确性

- 所有轮次全部点对 ping 成功。
- `FragOKs = 0`、`ReasmOKs = 0`，MTU 9000 下无 IP 分片/重组。
- 聚合交付、每对公平性、丢包率、抖动均在 base/opt 之间保持在同一水平。
- 共享信道语义未改变。

## 5. eventfd 唤醒次数验证（N=16，5 秒 bpftrace 抽样）

| 指标 | base | opt | 变化 |
|---|---:|---:|---:|
| 16 个 emane 进程 `eventfd_write` 总数 | 1,251,427 | 958,861 | **-23.4%** |
| 单进程范围 | 75,124 – 81,294 | 57,570 – 62,029 | — |

解读：合并唤醒确实减少了约四分之一 eventfd 写入，但没有接近“每批一次”的理想值。原因是当前每进程 emane 仅占用约 0.5 核，新包到达时 worker 通常已经把上一批处理完并进入 `epoll_wait`，`bNotified_` 已复位，因此下一个包仍触发一次唤醒。也就是说，本轮收益主要来自回调内联、队列复用、参数与搬移减少以及部分唤醒合并；若要进一步降低唤醒系统调用，需要让 worker 在空闲判断上做自适应短时 spin/poll（或考虑 futex 直接唤醒），并权衡空转 CPU 成本。

## 6. 复现命令

```bash
cd /home/gtx/emane/letce2-plugin-docker

# 3 轮交替 A/B，N=16
sudo env ROUNDS=3 DUR=20 BW=30M \
  bash tools/queue-ab.sh 16 base=emane-srcprof-base opt=emane-srcprof-opt

# 2 轮交替 A/B，N=24
sudo env ROUNDS=2 DUR=20 BW=30M \
  bash tools/queue-ab.sh 24 base=emane-srcprof-base opt=emane-srcprof-opt

# 单轮 + eventfd 写入次数统计（trace 会引入额外开销，仅用于事件计数）
sudo env IMAGE=emane-srcprof-opt TAG=traceopt DUR=5 TRACE_EVENTFD=1 \
  bash tools/queue-bench.sh 16
```

结果输出：`queue-results/ab-n{16,24}/results.csv`、各轮目录下的 `metrics.json` / `perf.csv`，以及 `eventfd.txt`。

## 7. 后续方向

1. **统计热路径去锁**：`enqueue/worker` 每包仍有约 5 次 `StatisticNumeric` 互斥锁与 2 次 `RunningAverage` double 除法，可改为本地累积/按批 flush。
2. **消除 packet 拷贝与堆分配**：每次入队捕获 `UpstreamPacket`/`DownstreamPacket` 会拷贝 pImpl（`UpstreamPacket` 一次 `new Implementation`，`DownstreamPacket` 深拷贝 segments）；可考虑移动所有权或内联/共享布局。
3. **唤醒策略**：基于 eventfd 计数结论，评估 worker 短时自适应 spin 或 futex 唤醒，降低空闲态每包一次的系统调用。
4. **OTA/PHY 路径**：`OTAManager::processOTAMessage`、`FrameworkPHY` 与内核 UDP 多播路径仍有较大开销，可继续做批量收发、对象复用与热点日志/统计清理。
