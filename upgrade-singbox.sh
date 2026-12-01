#!/bin/bash
# upgrade-singbox.sh — 只升 s-ui 里编进去的 sing-box 内核，面板版本不动。
#
# 原理：s-ui 把 sing-box 当 Go 库编进 sui 一个二进制（go.mod 里钉版本），
# 没有独立的 sing-box 文件可换。旧版脚本要在目标机器上装 git+go 现编译，
# 面板机一般没这个环境。现在改走仓库 CI：GitHub 上跑一次
# 「Build core-only release」工作流，它把 go.mod 的 sing-box 版本顶上去、
# 打 core-v<版本> 标签，正式 Release 流水线随即按同一套配方（前端、
# cronet、全平台、SHA256SUMS）把整包编出来、挂到同名 Release 下。
# 本脚本只做下载：从 core-v<版本> Release 里取本机平台的整包，验
# SHA256，只把里面的 sui 二进制换上，面板的其它文件一律不动。
#
# 用法（在目标机器上 root 运行）：
#   ./upgrade-singbox.sh              # 升到 sing-box 最新稳定版
#   ./upgrade-singbox.sh 1.14.7       # 升到指定版本
#   ./upgrade-singbox.sh v1.14.7
#
# 环境变量：
#   SUI_REPO   fork 地址（默认 https://github.com/freedomdb/s-ui）
#   SUI_DIR    安装目录（默认 /usr/local/s-ui）
#   DRY_RUN=1  只下载+验包+报告，不换二进制、不动服务
#
# 安全：换二进制前自动备份 sui.bak-<时间戳>；新版起不来自动回滚。
# 需求：curl、tar、sha256sum、grep，都是系统常备件，不再需要 git / go。
# （读二进制内嵌版本用 grep 直扫，不用 strings——精简系统上没装 binutils，
# 2026-12-02 在 Sin-01 实测过。）
#
# 注意：目标版本若还没在仓库里编过（没有 core-v<版本> 这个 Release），
# 下载会 404 —— 先去仓库 Actions 里跑一次 Build core-only release。

set -euo pipefail

SUI_REPO="${SUI_REPO:-https://github.com/freedomdb/s-ui}"
SUI_DIR="${SUI_DIR:-/usr/local/s-ui}"
SB_MODULE="github.com/sagernet/sing-box"
REPO_SLUG="${SUI_REPO#https://github.com/}"

red='\033[0;31m'; green='\033[0;32m'; yellow='\033[0;33m'; plain='\033[0m'
logi() { echo -e "${green}[INFO]${plain} $*"; }
logw() { echo -e "${yellow}[WARN]${plain} $*"; }
loge() { echo -e "${red}[ERR ]${plain} $*" >&2; }

[[ $EUID -eq 0 ]] || { loge "要 root 运行"; exit 1; }
for c in curl tar sha256sum grep; do
    command -v "$c" >/dev/null 2>&1 || { loge "缺命令：$c"; exit 1; }
done
[[ -x "$SUI_DIR/sui" ]] || { loge "没找到 $SUI_DIR/sui，s-ui 没装？"; exit 1; }

platform() {
    case "$(uname -m)" in
    x86_64 | x64 | amd64) echo 'amd64' ;;
    i*86 | x86) echo '386' ;;
    armv8* | armv8 | arm64 | aarch64) echo 'arm64' ;;
    armv7* | armv7 | arm) echo 'armv7' ;;
    armv6* | armv6) echo 'armv6' ;;
    armv5* | armv5) echo 'armv5' ;;
    s390x) echo 's390x' ;;
    *) loge "不支持的架构：$(uname -m)"; exit 1 ;;
    esac
}

embedded_sb_version() { # 读二进制里编进去的 sing-box 版本（Go build info 是 tab 分隔的 dep 行，明文存着，grep 直扫即可）
    local v
    v="$(grep -a -o -P "dep\t${SB_MODULE}\t\\Kv[^\\t]+" "$1" 2>/dev/null | head -n1 || true)"
    if [[ -z "$v" ]] && command -v strings >/dev/null 2>&1; then
        v="$(strings -n 8 "$1" 2>/dev/null | awk -F'\t' -v m="$SB_MODULE" '$1=="dep" && $2==m {print $3; exit}')"
    fi
    printf '%s' "$v"
}

OLD_VER="$(embedded_sb_version "$SUI_DIR/sui" || true)"
logi "当前 sui 里编的 sing-box 版本：${OLD_VER:-读不到}"

# ---------- 定目标版本 ----------
TARGET="${1:-}"
if [[ -z "$TARGET" || "$TARGET" == "latest" ]]; then
    # 走 Go 模块代理查最新版：没有 GitHub API 那种按 IP 的限额。
    TARGET="$(curl -fsSL "https://proxy.golang.org/${SB_MODULE}/@latest" \
        | grep -oE '"Version": ?"v[^"]+"' | head -n1 | sed -E 's/.*"v([^"]+)".*/\1/' || true)"
    [[ -n "$TARGET" ]] || { loge "拿不到 sing-box 最新版本号"; exit 1; }
fi
TARGET="${TARGET#v}"
logi "目标 sing-box 版本：v$TARGET"
if [[ "$OLD_VER" == "v$TARGET" ]]; then
    logi "已经是这个版本了，不折腾。"
    exit 0
fi

# ---------- 下载整包并验签 ----------
PLAT="$(platform)"
TAG="core-v$TARGET"
BASE="https://github.com/${REPO_SLUG}/releases/download/${TAG}"
PKG="s-ui-linux-${PLAT}.tar.gz"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
cd "$WORK"

logi "下载 ${BASE}/${PKG}"
if ! curl -fLsS -o "$PKG" "${BASE}/${PKG}"; then
    loge "下载失败。${TAG} 这个版本可能还没编过：先去仓库 Actions 跑一次「Build core-only release」。"
    exit 1
fi
curl -fLsS -o SHA256SUMS "${BASE}/SHA256SUMS" || { loge "拿不到 SHA256SUMS，拒绝安装未验签的包"; exit 1; }
grep -E "  ${PKG}\$" SHA256SUMS | sha256sum -c - || { loge "SHA256 对不上，包已弃"; exit 1; }
logi "SHA256 验过"

tar -xzf "$PKG"
NEWBIN="$WORK/s-ui/sui"
[[ -x "$NEWBIN" ]] || { loge "包里没有 s-ui/sui，这个包不对"; exit 1; }
NEW_VER="$(embedded_sb_version "$NEWBIN" || true)"
logi "新二进制里编的 sing-box 版本：${NEW_VER:-读不到}"
[[ "$NEW_VER" == "v$TARGET" ]] || { loge "新二进制的内核版本不是 v$TARGET，拒绝替换"; exit 1; }

if [[ "${DRY_RUN:-}" == "1" ]]; then
    logi "DRY_RUN：下载与验包都过了，未替换二进制、未动服务。"
    exit 0
fi

# ---------- 换二进制（带备份与回滚） ----------
BAK="$SUI_DIR/sui.bak-$(date +%Y%m%d%H%M%S)"
cp -a "$SUI_DIR/sui" "$BAK"
logi "已备份当前二进制到 $BAK"

rollback() {
    logw "新二进制起不来，回滚到 $BAK"
    systemctl stop s-ui 2>/dev/null || true
    cp -a "$BAK" "$SUI_DIR/sui"
    systemctl start s-ui || true
}

systemctl stop s-ui
install -m 755 "$NEWBIN" "$SUI_DIR/sui"
if ! systemctl start s-ui; then
    rollback
    loge "升级失败，已回滚"
    exit 1
fi
# 起来不算完：守几秒看它会不会随即崩掉
ok=1
for _ in 1 2 3 4 5; do
    sleep 2
    systemctl is-active --quiet s-ui || { ok=0; break; }
done
if [[ "$ok" != "1" ]]; then
    rollback
    loge "新二进制起来又崩了，已回滚"
    exit 1
fi
logi "升级完成：sing-box ${OLD_VER:-?} → v$TARGET（面板版本未动，备份在 $BAK）"
