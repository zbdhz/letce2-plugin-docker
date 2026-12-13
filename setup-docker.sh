#!/bin/bash
#
# 一次性环境准备脚本：
#   1. 切换 apt 源到 NJU（直连 23MB/s；tuna/ustc 对本机出口 IP 返回 403）
#   2. 移除之前配置的 apt 代理（NJU 直连即可，避免依赖不稳定的本地代理）
#   3. 安装 docker.io + docker compose v2
#   4. 让 docker daemon 走本地代理（Docker Hub 直连不通，只能走 127.0.0.1:1315）
#   5. 把 gtx 加入 docker 组
#
# 用法：  sudo bash /home/gtx/emane/setup-docker.sh
#
set -euo pipefail

PROXY="http://localhost:1315/"
MIRROR="https://mirrors.nju.edu.cn/ubuntu/"
SOURCES_LIST="/etc/apt/sources.list"

if [ "$(id -u)" -ne 0 ]; then
    echo "请用 sudo 运行：sudo bash $0" >&2
    exit 1
fi

echo "==> [1/5] 备份并切换 apt 源到 NJU"
if [ ! -f "${SOURCES_LIST}.orig" ]; then
    cp "${SOURCES_LIST}" "${SOURCES_LIST}.orig"
    echo "    已备份原源到 ${SOURCES_LIST}.orig"
fi
cat > "${SOURCES_LIST}" <<EOF
deb ${MIRROR} jammy main restricted universe multiverse
deb ${MIRROR} jammy-updates main restricted universe multiverse
deb ${MIRROR} jammy-backports main restricted universe multiverse
deb ${MIRROR} jammy-security main restricted universe multiverse
EOF

echo "==> [2/5] 移除 apt 代理（改为直连 NJU）"
rm -f /etc/apt/apt.conf.d/95local-proxy

echo "==> [3/5] 安装 docker"
apt-get update
DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    docker.io docker-compose-v2 docker-buildx

echo "==> [4/5] 配置 docker daemon 代理"
mkdir -p /etc/systemd/system/docker.service.d
cat > /etc/systemd/system/docker.service.d/http-proxy.conf <<EOF
[Service]
Environment="HTTP_PROXY=$PROXY"
Environment="HTTPS_PROXY=$PROXY"
Environment="NO_PROXY=localhost,127.0.0.1,::1"
EOF
systemctl daemon-reload
systemctl enable --now docker
systemctl restart docker

echo "==> [5/5] 将 gtx 加入 docker 组"
usermod -aG docker gtx

echo
echo "==> 验证"
docker version --format 'server: {{.Server.Version}}' || true
docker compose version || true

echo
echo "完成。请执行 'newgrp docker' 或重新登录，使 docker 组生效。"
