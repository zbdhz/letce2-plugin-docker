#!/bin/bash
#
# 在宿主机安装 EMANE / opentestpoint（host 侧 emaneeventservice、otestpoint-broker 需要）
# 安装内容与 emane-bundle 镜像一致：bundle 里除 dev/debug 外的所有 deb
#
# 用法：  sudo bash /home/gtx/emane/setup-host-emane.sh
#
set -euo pipefail

BUNDLE_DIR="/home/gtx/emane/bundle/emane-1.5.3-release-1/debs/ubuntu-22_04/amd64"

if [ "$(id -u)" -ne 0 ]; then
    echo "请用 sudo 运行：sudo bash $0" >&2
    exit 1
fi

if [ ! -d "$BUNDLE_DIR" ]; then
    echo "找不到 bundle 目录：$BUNDLE_DIR" >&2
    exit 1
fi

cd "$BUNDLE_DIR"

DEBS="$(find .. -name '*.deb' -print | egrep -v '(dev|debug)')"
echo "==> 待安装 $(echo "$DEBS" | wc -l) 个包"

DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends $DEBS

echo
echo "==> 验证"
for c in emane emaneeventservice otestpoint-broker emaneevent-tdmaschedule; do
    printf '%-26s ' "$c"
    command -v "$c" || echo "缺失"
done
emane --version
