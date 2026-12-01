#!/bin/bash
# upgrade-singbox.sh — 只升 s-ui 里编进去的 sing-box 内核，面板版本不动。
#
# 原理：s-ui 把 sing-box 当 Go 库编进 sui 一个二进制（go.mod 里钉版本），
# 没有独立的 sing-box 文件可换。所谓“单独升级 sing-box”就是：
# 拉自己的 fork → 改 go.mod 的 sing-box 版本 → 重新编译 → 换二进制。
#
# 用法（在目标机器上 root 运行）：
#   ./upgrade-singbox.sh              # 升到 sing-box 最新稳定版
#   ./upgrade-singbox.sh 1.14.7       # 升到指定版本
#   ./upgrade-singbox.sh v1.15.0-alpha.16
#   ./upgrade-singbox.sh testing      # 直接跟 sing-box 的 testing 分支（慎用）
#
# 环境变量：
#   SUI_REPO   fork 地址（默认 https://github.com/freedomdb/s-ui）
#   SUI_SRC    源码目录（默认 /usr/local/src/s-ui-fork，复用不重拉）
#   SUI_DIR    安装目录（默认 /usr/local/s-ui）
#
# 安全：换二进制前自动备份 sui.bak-<时间戳>；新版起不来自动回滚。
# 需求：git、go（版本 >= fork go.mod 里写的 go 版本）、curl。
# 前端没动过就不用 npm；只有 web/html 为空时才需要跑一次前端构建。

set -euo pipefail

SUI_REPO="${SUI_REPO:-https://github.com/freedomdb/s-ui}"
SUI_SRC="${SUI_SRC:-/usr/local/src/s-ui-fork}"
SUI_DIR="${SUI_DIR:-/usr/local/s-ui}"
SB_MODULE="github.com/sagernet/sing-box"

red='\033[0;31m'; green='\033[0;32m'; yellow='\033[0;33m'; plain='\033[0m'
logi() { echo -e "${green}[INFO]${plain} $*"; }
logw() { echo -e "${yellow}[WARN]${plain} $*"; }
loge() { echo -e "${red}[ERR ]${plain} $*" >&2; }

[[ $EUID -eq 0 ]] || { loge "要 root 运行"; exit 1; }
for c in git go curl; do
    command -v "$c" >/dev/null 2>&1 || { loge "缺命令：$c"; exit 1; }
done
[[ -x "$SUI_DIR/sui" ]] || { loge "没找到 $SUI_DIR/sui，s-ui 没装？"; exit 1; }

embedded_sb_version() { # 读二进制里编进去的 sing-box 版本
    go version -m "$1" 2>/dev/null | awk -v m="$SB_MODULE" '$1=="dep" && $2==m {print $3}'
}

OLD_VER="$(embedded_sb_version "$SUI_DIR/sui" || true)"
logi "当前 sui 里编的 sing-box 版本：${OLD_VER:-读不到}"

# ---------- 定目标版本 ----------
TARGET="${1:-}"
if [[ -z "$TARGET" || "$TARGET" == "latest" ]]; then
    TARGET="$(curl -fsSL https://api.github.com/repos/SagerNet/sing-box/releases/latest \
        | grep -m1 '"tag_name"' | cut -d'"' -f4)"
    [[ -n "$TARGET" ]] || { loge "拿不到 sing-box 最新版本号"; exit 1; }
fi
[[ "$TARGET" == v* ]] || [[ "$TARGET" == *-* ]] || TARGET="v$TARGET"
logi "目标 sing-box 版本：$TARGET"
if [[ "$OLD_VER" == "$TARGET" ]]; then
    logi "已经是这个版本了，不折腾。"; exit 0
fi

# ---------- 拉 fork 源码 ----------
if [[ -d "$SUI_SRC/.git" ]]; then
    logi "更新源码：$SUI_SRC"
    git -C "$SUI_SRC" pull --ff-only
else
    logi "克隆 fork：$SUI_REPO → $SUI_SRC"
    mkdir -p "$(dirname "$SUI_SRC")"
    git clone "$SUI_REPO" "$SUI_SRC"
fi
cd "$SUI_SRC"
git submodule update --init --recursive >/dev/null 2>&1 || true

# go 版本对一下 go.mod 的要求
NEED_GO="$(awk '/^go /{print $2; exit}' go.mod)"
HAVE_GO="$(go env GOVERSION | sed 's/^go//')"
if [[ "$(printf '%s\n%s\n' "$NEED_GO" "$HAVE_GO" | sort -V | head -1)" != "$NEED_GO" ]]; then
    loge "go 版本不够：装的是 $HAVE_GO，go.mod 要 >= $NEED_GO。先升 go 再来。"
    exit 1
fi

# ---------- 改依赖 + 编译 ----------
logi "go get $SB_MODULE@$TARGET"
go get "$SB_MODULE@$TARGET"
go mod tidy

# 前端：web/html 有现成的就跳过（前端没动），空的才构建一次
if [[ ! -s web/html/index.html ]]; then
    command -v npm >/dev/null 2>&1 || { loge "web/html 是空的且没装 npm，先跑一次官方 build.sh 或装 node"; exit 1; }
    logi "构建前端（只这一次）"
    (cd frontend && npm i && npm run build)
    mkdir -p web/html && rm -rf web/html/* && cp -R frontend/dist/* web/html/
fi

logi "编译 sui（只后端）"
# shellcheck disable=SC1091
. ./build-tags.sh
TAGS="$(tags_for dev)"
LDFLAGS="$(ldflags_for dev)"
go build -ldflags "$LDFLAGS" -tags "$TAGS" -o sui.new main.go

NEW_VER="$(embedded_sb_version ./sui.new || true)"
logi "新二进制里的 sing-box 版本：${NEW_VER:-读不到}"
if [[ -n "$NEW_VER" && "$NEW_VER" != "$TARGET" && "$TARGET" == v*.*.* ]]; then
    logw "编出来的版本（$NEW_VER）和目标（$TARGET）对不上，继续装但心里有数"
fi

# ---------- 换二进制（带回滚） ----------
TS="$(date +%Y%m%d%H%M%S)"
BAK="$SUI_DIR/sui.bak-$TS"
cp -a "$SUI_DIR/sui" "$BAK"
logi "旧二进制已备份：$BAK"

svc_stop() { systemctl stop s-ui 2>/dev/null || rc-service s-ui stop 2>/dev/null || true; }
svc_start() { systemctl start s-ui 2>/dev/null || rc-service s-ui start 2>/dev/null || true; }
svc_ok() {
    sleep 3
    if command -v systemctl >/dev/null 2>&1; then
        systemctl is-active --quiet s-ui
    else
        rc-service s-ui status >/dev/null 2>&1
    fi
}

svc_stop
install -m 0755 sui.new "$SUI_DIR/sui"
(cd "$SUI_DIR" && ./sui migrate >/dev/null 2>&1 || true)
svc_start

if svc_ok; then
    logi "升级完成：sing-box ${OLD_VER:-?} → ${NEW_VER:-$TARGET}，面板版本没动。"
    logi "回滚命令：systemctl stop s-ui && cp $BAK $SUI_DIR/sui && systemctl start s-ui"
else
    loge "新版没起来，自动回滚"
    svc_stop
    cp -a "$BAK" "$SUI_DIR/sui"
    svc_start
    svc_ok && logi "已回滚到旧版，服务恢复。" || loge "回滚后仍没起来，手动查：journalctl -u s-ui -n 50"
    exit 1
fi
