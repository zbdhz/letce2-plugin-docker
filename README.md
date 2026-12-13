# letce2-plugin-docker

letce2 plugin providing docker configuration and node templates with
start and stop commands to execute experiments.

## Overview

本插件为 [letce2](https://github.com/adjacentlink/letce2) 提供 Docker 后端，
将 [EMANE](https://github.com/adjacentlink/emane)（实时分布式无线网络仿真器）
的实验节点容器化，替代传统的 LXC 部署方式。

核心设计为**双容器模型**：每个实验节点由一对容器组成——

- `letce2-<node>`：EMANE 容器，运行 `emane` 仿真进程（NEM/PHY/MAC）
- `letce2-<node>-biz`：业务容器，运行真实协议栈（olsrd/mgen 等）

两容器间通过 veth 对连接，仿真面与业务面解耦：

```
┌──────────────┐   veth    ┌─────────────────────────┐
│  biz 容器     │◄────────►│  EMANE 容器              │
│  olsrd/mgen  │  (emane0) │  Raw Transport → NEM     │
│ 10.10.0.N/24 │           │  PHY/MAC → OTA 组播       │
└──────────────┘           └─────────────────────────┘
         ▲                          ▲
         │ veth                     │ backchan0 (10.100.0.N/24)
         │                          │
┌────────┴──────────────────────────┴─────────────┐
│ docker bridge: ota1 (10.100.0.0/24)             │
│ OTA 组播 224.1.2.8:45702/45703 + 控制面           │
└─────────────────────────────────────────────────┘
```

## Quick Start

### 1. 宿主机准备

```bash
# 安装 Docker（如未安装）
sudo bash setup-docker.sh

# 安装宿主机侧 EMANE（emaneeventservice / otestpoint-broker）
sudo bash setup-host-emane.sh
```

### 2. 安装 letce2 与插件

```bash
git clone https://github.com/adjacentlink/letce2 && cd letce2
sed -e 's/@VERSION@/0.2.13/' setup.py.in > setup.py
pip3 install --user -e .

cd ../letce2-plugin-docker
pip3 install --user -e .
```

### 3. 运行示例实验

```bash
cd example/ieee80211abg-01

letce2 docker build     # 渲染配置 + 构建镜像
letce2 docker start     # 拉起容器 + 组网 + 启动仿真
letce2 docker stop      # 停止并清理
```

验证业务面连通性：

```bash
docker exec letce2-node-1-biz ping -c 4 10.10.0.2
```

## 命令

| 命令 | 作用 |
|------|------|
| `letce2 docker build` | 渲染 Mako 模板生成节点配置，构建 emane/biz 镜像 |
| `letce2 docker start` | 拉起容器、建立 veth、启动宿主机 eventservice/broker、启动各节点 EMANE |
| `letce2 docker stop` | `compose down`、停止宿主机服务、恢复内核参数 |
| `letce2 docker clean` | 删除生成物与镜像 |

## 节点内部数据流

发送方向（接收相反）：

```
biz: mgen/ping → IP 栈(10.10.0.N) → olsrd → veth
    → emane0 (raw, 无 IP) → Raw Transport → NEM MAC(ieee80211abg)
    → NEM PHY (路径损耗/PCR 判定) → OTA 组播 224.1.2.8:45702
```

路径损耗等无线特性由宿主机 `emaneeventservice` 读取 `scenario.eel`
定时注入（EEL 事件经 45703 组播），业务容器感知到的只是一块普通网卡。

## 已知问题与修复记录

### 1. eelgenerator.xml 引用 EMANE 1.5.3 不存在的 loader

- **现象**：`emaneeventservice` 启动时 ABORT：`Factory exception
  libeelloaderpathlossex.so: cannot open shared object file`；
  容器全部 Up 但 biz 容器间 ping 100% 丢包
- **根因**：上游模板 `example/templates/host/eelgenerator.xml` 包含
  `pathlossex:eelloaderpathlossex:delta`，而 EMANE 1.5.3 只提供
  `libeelloaderpathloss.so`，没有 `pathlossex`
- **修复**：从模板中删除 `pathlossex` 行，重新 `letce2 docker build`
  （已在本仓库修复）

### 2. 容器内 apt 失败：代理环境变量大小写

- **现象**：镜像构建时 apt 报 `Clearsigned file isn't valid, got 'NOSPLIT'`
- **根因**：apt 只识别小写 `http_proxy`，大写 `HTTP_PROXY` 被忽略，
  导致请求绕过代理直连镜像站，拿到的是校园网认证页
- **修复**：构建与运行时统一使用小写 `http_proxy`/`https_proxy`

### 3. docker.sock 权限 denied（进程凭证快照）

- **现象**：`/etc/group` 已有 `docker:x:gtx`，但已打开的终端仍报
  `permission denied ... /var/run/docker.sock`
- **根因**：进程的补充组凭证在**登录时快照**，`usermod -aG` 不会
  影响已运行的进程；IDE 新开终端继承旧进程组
- **修复**：`newgrp docker` 或 `sg docker -c '...'`

## 实时调度说明

`start` 时会设置 `kernel.sched_rt_runtime_us=-1`（关闭 RT throttling，
默认为 950000，即给非实时线程保留 5% CPU），`stop` 时恢复。
EMANE 的实时仿真线程需要 `SCHED_FIFO`，throttling 会导致仿真时间漂移。
容器通过 `cap_add: SYS_NICE` 获得设置实时优先级的权限。

## License

BSD
