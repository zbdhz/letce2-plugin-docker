# 规模化性能瓶颈分析（EMANE + Docker 仿真平台）

本文记录在 `letce2-plugin-docker` 上做规模实验时发现的性能退化现象、定位过程、根因与改进方向。

## 1. 结论摘要

规模变大后吞吐无法打满、时延劣化，根因不是无线信道容量，而是**软件驱动的 CPU 瓶颈**，由两个因素叠加：

1. **OTA 组播扇出导致的 O(N²) 处理量**：EMANE 每个节点发出的每一帧都会通过 OTA 组播经 docker bridge 复制到**所有 N 个 EMANE 容器**，每个 NEM 的 PHY 都会处理该帧（即使跨对 150 dB 路损的帧最终被丢弃，也要先做 SNR/路损判定）。CPU 需求约为 N（节点数）× 帧率（约 N/2 对并发）≈ **O(N²)**。
2. **实时调度饿死非实时进程**：EMANE 线程为 `SCHED_RR`、RTPRIO 50/51，而 `letce2 docker start` 将 `kernel.sched_rt_runtime_us` 设为 `-1`（关闭 RT 限流）。当 EMANE 容器与 iperf3 业务容器共享同一 cpuset（4 核）时，RT 线程抢占 CPU，iperf3 几乎拿不到时间片，发送端达不到目标速率，且各对吞吐严重不公平。

额外注意：**判断“是否打满带宽”应看实际交付吞吐 vs 单对饱和值，不能看丢包率**。CPU 饿死发送端时会出现“丢包率很低但吞吐也很低”的假象。

## 2. 测量方法

### 2.1 eBPF 逐包分段时延

使用 `tools/scale-breakdown.bt`（`bpftrace` kprobe）对 node-1-biz → node-2-biz 的单个包做分段打点：

| 分段 | 位置 | 含义 |
|---|---|---|
| d01 | `dev_queue_xmit`（node-1-biz，len=98）→ `netif_rx`（emane0，len=84） | veth: biz → emane 容器 |
| d12 | → `udp_sendmsg`（UDP 45702） | transport 收包 → NEM 处理 → OTA 发送 |
| d23 | → `udp_queue_rcv_skb` 首个监听者（skb->len == @ota_len） | OTA 组播首包到达 |
| dfan | 首个监听者 → 最后一个监听者 | OTA 组播扇出扩散（随 N 增长） |
| d34 | → `dev_queue_xmit`（emane0，len=98） | 首包到达 → node-2 NEM 处理后向下行发包 |
| d45 | → `netif_rx`（node-2-biz，len=84） | veth: emane 容器 → node-2-biz |
| total | t5 - t0 | 全链路单向时延 |

说明：OTA 报文长度随 NEM 数变化（3 节点 252B、5 节点 240B），脚本在 t2 动态记录 `@ota_len` 而不是硬编码长度；高流量下每 4 个包输出 1 条样本以降低 `printf` 开销，并用 `d01+d12+d23+d34+d45 == total` 做样本自洽校验。

### 2.2 拓扑与带宽打满测试

- 点对点拓扑：N 个节点组成 N/2 对（1↔2、3↔4、…），**对内路损 70 dB，跨对 150 dB 隔离**，避免共享信道竞争/丢包影响。
- 每对同时运行 `iperf3 -u -b 30M -t 15`，测聚合交付吞吐与每对公平性。
- 单对饱和基线：`unicastrate` index 12 = 54 Mbps PHY 速率（mode 3 / 802.11bg）；30M 与 100M 目标下实际交付分别为 **16.55 / 16.72 Mbps**，确认单对饱和吞吐约 **16.6 Mbps**。
- CPU 限制：容器 + 宿主机 eventservice/broker 通过 `docker update --cpuset-cpus` / `taskset` 限制在 CPU 0-3；iperf3 运行于 biz 容器中。

## 3. 实验结果

### 3.1 分段时延随节点数变化（均值 μs，括号为 p95）

250 pps 高流量、4 核 cpuset：

| 分段 | N=3 | N=6 | N=12 | N=24 | 趋势 |
|---|---:|---:|---:|---:|---|
| d01 veth(biz→emane) | 1.9 | 2.0 | 2.0 | 2.0 | 不变 |
| d12 transport→NEM→OTA | 192 (585) | 195 (580) | 193 (579) | 200 (576) | 基本不变 |
| d23 OTA 首包到达 | 10.1 | 14.1 | 12.9 | 12.9 | 基本不变 |
| **dfan OTA 扇出扩散** | 20.9 (35) | 46.7 (77) | 83.3 (144) | **150.2 (264)** | **约 7 倍** |
| **d34 首包→node-2 NEM 下行** | 423.8 (450) | 428.5 (466) | 475.5 (516) | **540.2 (628)** | **+27%** |
| d45 veth(emane→biz) | 2.0 | 2.2 | 2.1 | 2.1 | 不变 |
| **全链路** | **631.5** (1016) | **642.9** (1022) | **687.4** (1061) | **758.6** (1149) | **+20%** |
| 全程 p99 | 1039 | 1056 | 1093 | **1253** | +21% |

对比：5 pps 低流量且不限核时，全链路 N=3→24 仅 +2.4%（633→648 μs），说明规模劣化在低负载/多核下被掩盖。

### 3.2 饱和带宽随节点数变化（4 核 cpuset，每对目标 30 Mbps）

| N | 对数 | 聚合交付 | 每对均值 | 每对范围 | 发送均值 | 能否打满（理想=对数×16.55） |
|---:|---:|---:|---:|---:|---:|---|
| 2 | 1 | 16.55 Mbps | 16.55 | 16.55–16.55 | 30.0 | ✅ 100% |
| 4 | 2 | 33.16 Mbps | 16.58 | 16.58–16.58 | 30.0 | ✅ 100% |
| 8 | 4 | 60.45 Mbps | 15.11 | 15.10–15.12 | 30.0 | 🟡 ~91% |
| 16 | 8 | 53.45 Mbps | 6.68 | 3.07–12.85 | 9.75 | ❌ ~40% |
| 24 | 12 | 39.30 Mbps | 3.28 | 0.81–7.07 | 6.11 | ❌ ~20% |

### 3.2.1 解除 CPU 限制后的基线（40 核，不设 cpuset）

为了区分“模型本身的 CPU 开销”和“4 核限制/RT 抢占”，在同一台 40 核机器上解除 CPU 限制重跑同样的点对点饱和测试：

| N | 对数 | 4 核聚合交付 | 40 核聚合交付 | 40 核每对均值 | 40 核每对范围 | 打满率（理想=对数×16.55） |
|---:|---:|---:|---:|---:|---:|---|
| 8 | 4 | 60.45 Mbps | **67.25 Mbps** | 16.81 | 16.77–16.87 | ~101%（噪声内） |
| 16 | 8 | 53.45 Mbps | **131.89 Mbps** | 16.49 | 16.42–16.55 | **99.6%** |
| 24 | 12 | 39.30 Mbps | **189.05 Mbps** | 15.75 | 15.74–15.77 | **95.2%** |

结论：解除核数限制后，N=8/16 基本线性打满，N=24 仍接近线性（约 95%，有轻微 CPU 竞争）。这确认了 4 核下的吞吐崩塌是 **CPU 资源不足 + RT 抢占** 导致的，而不是无线信道或点对点拓扑本身的问题；同时验证了 EMANE 共享信道 CPU 需求随规模增长（N=24 在 40 核上已出现约 5% 偏差）。

### 3.3 根因验证（N=16，8 对）

1. **全部容器限 4 核（CPU 0-3）**，14s 采样：
   - `emane` 16 个进程合计 **3.22 核**（16 核环境里 CPU0-3 利用率 88%，其余 36 核 0.3–2.7%）
   - `iperf3` 合计仅 **0.07 核**；olsrd / otestpointd / eventservice 约 0 核
   - 每对发送 3.56–13.67 Mbps（目标 30M），丢包很低——发送端被饿死
   - 聚合交付 45.25 Mbps

2. **把 biz（iperf3）挪到 CPU 4-7，emane 仍在 0-3**：
   - iperf3 每对发送恢复 **30.0 Mbps**（全部达到目标）
   - 交付 5.56–6.12 Mbps/对，聚合 **46.51 Mbps**，公平性恢复
   - emane 占 **3.10 核**，CPU 0-3 89.5% 忙 → 瓶颈仍是 EMANE CPU
   - 进程调度策略 `ps -L`：EMANE 线程 `CLS=RR RTPRIO=50/51`，`kernel.sched_rt_runtime_us=-1`

3. **把 emane 容器放宽到 8 核（0-7），iperf 放 8-11**：
   - emane 占 **6.39 核**
   - 每对交付 12.33–12.39 Mbps，聚合 **98.93 Mbps**（约为 4 核的 2.13 倍）→ **CPU-bound 线性**
   - 采样 16 个 emane 进程各自 CPU：0.29–0.50 核/进程，合计 6.28 核（**所有节点都在处理所有对发出的 OTA 帧**，不只是自己那一对）

### 3.4 火焰图剖析（N=16，饱和流量）

**采样方法**：为了让 perf 可靠展开用户态调用栈，使用 `-g -O3 -Wall -Wextra -fno-omit-frame-pointer -fno-optimize-sibling-calls` 重新编译 EMANE 源码并制作 `emane-srcprof` 镜像（其余事件与官方版本一致）；N=16（8 对）点对点拓扑、40 核不限核、每对 `iperf3 -u -b 30M -t 10`；对全部 16 个 `emane` 进程采样：

```bash
perf record -F 199 --call-graph fp -p $(pgrep -d, -x emane) -- sleep 12
perf script --symfs /proc/<emane-pid>/root -i perf.data \
  | stackcollapse-perf.pl > emane-n16.folded
flamegraph.pl --title "EMANE N=16 shared-channel saturation (130 Mbps delivered, 8 pairs, perf fp)" \
  --width 1600 --fontsize 12 emane-n16.folded > docs/flamegraph-n16.svg
```

采样期间聚合交付 **129.86 Mbps**（与 40 核基线 131.89 Mbps 一致），共 **24,595 个样本**；火焰图见 [flamegraph-n16.svg](flamegraph-n16.svg)。

**总体分布**：内核态相关路径占 **55.9%**（栈中出现 kernel 符号），纯用户态栈占 **44.1%**。

**主要热点（inclusive，占全部样本比例）**：

| 类别 | 符号 / 路径 | 占比 |
|---|---|---:|
| EMANE 用户态 | `NEMQueuedLayer::processWorkQueue` | **23.84%** |
| EMANE 用户态 | `OTAManager::processOTAMessage` | **16.91%** |
| EMANE 用户态 | `NEMQueuedLayer::handleProcessUpstreamPacket` | **15.29%** |
| EMANE 用户态 | `FrameworkPHY::processUpstreamPacket_i` | **7.98%** |
| 内核网络 | `udp_sendmsg` | **13.63%** |
| 内核网络 | `net_rx_action`（软中断收包） | **13.20%** |
| 内核网络 | `ip_mc_output`（多播输出路径） | **12.90%** |
| 内核网络 | `ip_do_fragment`（IP 分片！） | **11.96%** |
| 内核网络 | `dev_queue_xmit` | 5.14% |
| 内核网络 | `ip_defrag`（接收侧重装） | 3.48% |
| 内存分配 | `malloc` + `cfree` + `operator new` | 3.46% + 2.00% + 0.75% |
| 锁竞争 | `pthread_mutex_lock` / `unlock` | 1.81% / 0.81% |
| 系统调用返回 | `syscall_return_via_sysret` | 4.08%（self） |

**解读**：

1. **最大用户态热点是共享信道的 NEM 队列/OTA 报文处理**：`processWorkQueue`（23.84%）+ `processOTAMessage`（16.91%）+ `handleProcessUpstreamPacket`（15.29%），与“所有 NEM 都要处理每个同信道 OTA 帧”的模型开销直接对应。
2. **内核协议栈占一半以上**：UDP 多播发送、软中断收包和 IP 分片/重组显著。`ip_do_fragment` 11.96% 是之前未注意到的优化点——OTA UDP 报文超过 docker bridge 默认 1500 MTU 导致每帧被分片；可通过提高 `ota1` / `backchan` 的 MTU（如 9000）消除分片，不改变共享信道语义。
3. **分配与锁开销约 8%**：`malloc`/`cfree`/`new` + `pthread_mutex_lock`，指向 OTA 处理路径中的频繁分配与互斥；可在保持语义的前提下做对象复用、批量处理和队列优化。
4. **注意事项**：火焰图基于 frame pointer；系统库（如 libc）未全部带帧指针，少量跨 libc 的调用栈会截断（约 7.6% 浅栈），但不影响上述热点排序。

### 3.5 MTU 对照实验（消除 IP 分片）

模板支持给 OTA 网络配置 MTU（实验 cfg 中 `@bridge.0.mtu=9000`，渲染为 docker network 的 `com.docker.network.driver.mtu`）。对照设置：点对点拓扑、对内 70 dB / 跨对 150 dB、N=16（8 对）与 N=24（12 对）、每对 iperf3 UDP 30 Mbps × 15s、40 核不限核。

**IP 分片/重组计数（iperf 期间增量）**：

| 指标 | N=16 @1500 | N=16 @9000 | N=24 @1500 | N=24 @9000 |
|---|---:|---:|---:|---:|
| `FragOKs` | 171,220 | **0** | 244,656 | **0** |
| `FragCreates` | 342,440 | **0** | 489,312 | **0** |
| `ReasmOKs` | 2,568,300 | **0** | 5,627,088 | **0** |
| `InReceives` 增量 | 5,316,264 | **2,746,292** | 11,516,821 | **6,022,175** |

**吞吐与 CPU**：

| 规模 | MTU | 聚合交付 | 每对均值（范围） | 打满率（理想=对数×16.55） | emane CPU |
|---:|---:|---:|---:|---:|---:|
| N=16 | 1500 | 132.23 Mbps | 16.53 (16.47–16.56) | ~99.9% | 8.62 核 |
| N=16 | 9000 | 132.14 Mbps | 16.52 (16.43–16.61) | ~99.9% | **8.00 核（-7.2%）** |
| N=24 | 1500 | 188.93 Mbps | 15.74 (15.73–15.77) | ~95.1% | 19.35 核 |
| N=24 | 9000 | **193.20 Mbps** | **16.10** (16.07–16.13) | **~97.3%** | **18.66 核（-3.6%）** |

结论：MTU 9000 完全消除了 OTA IP 分片/重组（分片计数清零，`InReceives` 约减半）；N=16 已达协议饱和，收益体现为 emane CPU 降低约 7.2%；N=24 接近 CPU 饱和，收益转化为聚合吞吐 +2.3%、每对打满率 95.1% → 97.3%，公平性与共享信道语义不变。仅改变 OTA 传输层 IP 分片，不改变 EMANE OTA 载荷和无线信道模型。

### 3.6 NEMQueuedLayer 入队与唤醒路径优化

针对 3.4 节中最大的用户态热点 `NEMQueuedLayer::processWorkQueue`，在保持共享信道语义不变的前提下优化 eventfd 唤醒合并、worker 批量排空、队列/回调对象复用以及参数拷贝（`zbdhz/emane` 分支 `perf/nemqueuedlayer-enqueue-wakeup`，提交 `decbea5`）。

同时用 `perf stat`（task-clock/cycles/instructions）+ 多轮交替 A/B 稳定度量：N=16（3 轮）emane CPU **9.270 → 8.856 cores（-4.47%）**、cycles **-4.77%**；N=24（2 轮）emane CPU **18.663 → 17.947 cores（-3.84%）**、cycles **-4.04%**；吞吐、丢包与公平性持平。完成后端 eventfd 写入次数下降约 23.4%，说明低负载下队列常为空，剩余唤醒开销需要自适应 spin/futex 才能继续降低。

详细改动、测量方法与原始结果见 [nemqueuedlayer-optimization.md](nemqueuedlayer-optimization.md)。

## 4. 改进方向

1. **基准测试方法**：将仿真容器（emane）与业务/打流容器（biz/iperf3）分 cpuset，避免 RT 抢占把发送端饿死；统计口径使用“实际交付吞吐 vs 单对饱和值”。
2. **继续饱和所需的核数（线性外推）**：N=16 约需 8–9 核；N=24 约需 18–20 核（40 核解除 cpuset 实测 N=16 达 99.6%、N=24 达 95.2%）。
3. **不能用“按对隔离 OTA 组播组/频率”来治本**：无线信道本身就是共享的，EMANE 把每帧 OTA 送达所有同信道 NEM，让每个 PHY 做路损/SNR 判定，这是**正确的共享信道语义**（载波监听/干扰/多址都需要它）。给每对分配独立 OTA 组播组或不同 frequency 相当于把节点放到了不同信道上，会破坏“同一信道、150 dB 跨对衰减”的实验正确性；只有在实验本身要建模多信道网络时，才应显式配置信道分配，那是场景设计而非性能补丁。因此 NEM 数 × 帧处理的 CPU 开销在共享信道模型下是固有成本，不能通过“隔离组播”消除。
4. **保持语义不变的前提下优化**：
   - 给仿真足够的 CPU（按 N 线性/超线性预留核数），并把 emane 与 biz/iperf 分 cpuset，避免 RT 调度饿死业务进程导致基准测试失真。
   - 在 EMANE 源码层优化共享信道处理的常量开销：加快 PHY 的路损/SNR/PCR 判定路径、减少跨 NEM 的冗余拷贝与重复计算、对 OTA 收包做批量/缓存友好处理（例如按源/目的预过滤），但不改变“所有同信道 NEM 都参与信道与干扰建模”的语义。
   - 内核/组网层：减少 docker bridge/veth 多播复制与软中断开销（在保持 OTA 多播语义的前提下做批量分发、减少拷贝）；**已验证提高 OTA 网络 MTU 到 9000 可消除 `ip_do_fragment`/`ip_defrag`（N=24 吞吐 +2.3%，emane CPU -3.6%~-7.2%）**，剩余 `udp_sendmsg`/`ip_mc_output` 路径可继续评估批量收发。
   - 用户态热点：针对 `NEMQueuedLayer::processWorkQueue` / `OTAManager::processOTAMessage` / `processUpstreamPacket_i` 做无锁队列、对象复用、减少拷贝与批量处理（火焰图中 malloc/cfree/new + mutex 约 8%）。
   - 需要更大规模时，评估降低每个节点的仿真粒度（如只对关注区域内节点做完整 PHY 处理）必须非常谨慎，不能默认跳过真实的信道竞争/干扰判定。

## 5. 复现脚本

- `tools/scale-test.sh`：N 节点规模时延测量（支持 `CPUS`、`PING_COUNT`、`PING_INTERVAL`）
- `tools/bw-test.sh`：点对点拓扑 + iperf3 饱和带宽测量（支持 `CPUS`、`BW`、`DUR`）
- `tools/cpu_sampler.py`：按进程类别统计 CPU 核占用与每核利用率
- `tools/scale-breakdown.bt`：分段时延 eBPF 脚本
- `tools/breakdown.bt` / `tools/latency.bt`：早期单点时延与五段分解脚本
- `tools/mtu-test.sh` / `tools/mtu_frag.py`：MTU 1500 vs 9000 对照实验（吞吐、CPU、IP 分片/重组计数）
- `tools/queue-bench.sh` / `tools/queue-ab.sh` / `tools/bench-metrics.py`：NEMQueuedLayer 优化的稳定 A/B 基准（perf cycles/task-clock + 多轮交替 + 可选 eventfd 计数），详见 [nemqueuedlayer-optimization.md](nemqueuedlayer-optimization.md)
- 火焰图：[docs/flamegraph-n16.svg](flamegraph-n16.svg)（N=16 饱和流量，perf frame-pointer，24,595 样本）
