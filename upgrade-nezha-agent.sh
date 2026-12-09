#!/usr/bin/env bash
# 哪吒 nezha-agent 手动升级脚本
#
# 用法:
#   ./upgrade-nezha-agent.sh              升级到最新版
#   ./upgrade-nezha-agent.sh --check      只检查当前版和最新版，不升级
#   ./upgrade-nezha-agent.sh v2.5.0       升级到指定版本
#   ./upgrade-nezha-agent.sh --force      即使已是最新也重新安装一次
#
# 要求: 以 root 运行, 能访问 github.com / api.github.com
# 默认路径: 二进制 /opt/nezha/agent/nezha-agent, 配置 /opt/nezha/agent/config.yml
# 升级只替换二进制, 配置文件不动, UUID 和面板连接保持不变。
# 旧二进制会备份为 /opt/nezha/agent/nezha-agent.bak-<时间>, 升级失败时自动恢复并重启服务。

set -euo pipefail

AGENT_DIR="/opt/nezha/agent"
AGENT_BIN="${AGENT_DIR}/nezha-agent"
SERVICE="nezha-agent"
REPO="nezhahq/agent"

CHECK_ONLY=0
FORCE=0
TARGET_TAG=""
ORIG_ARGS=("$@")   # 解析会 shift 掉参数, 先存一份, 脱离终端重跑时要原样传回去

log()  { printf '[+] %s\n' "$*"; }
warn() { printf '[!] %s\n' "$*" >&2; }
die()  { printf '[x] %s\n' "$*" >&2; exit 1; }

usage() {
    cat <<'EOF'
用法:
  upgrade-nezha-agent.sh [--check] [--force] [vX.Y.Z]
    --check    只检查版本, 不升级
    --force    已是最新版时也重新安装一次
    vX.Y.Z     升级到指定版本, 不填则升级到最新版
EOF
}

# ---- 参数解析 ----
while [ $# -gt 0 ]; do
    case "$1" in
        --check) CHECK_ONLY=1; shift ;;
        --force) FORCE=1; shift ;;
        -h|--help) usage; exit 0 ;;
        v*.*) TARGET_TAG="$1"; shift ;;
        *) die "未知参数: $1, 用 --help 看用法" ;;
    esac
done

# ---- 前置检查 ----
[ "$(id -u)" -eq 0 ] || die "请用 root 运行"
[ -x "$AGENT_BIN" ] || die "没找到 agent: $AGENT_BIN"
command -v curl >/dev/null || die "需要 curl"
command -v sha256sum >/dev/null || die "需要 sha256sum"

# ---- 架构检测 ----
detect_arch() {
    case "$(uname -m)" in
        x86_64|amd64) echo amd64 ;;
        aarch64|arm64) echo arm64 ;;
        i386|i686) echo 386 ;;
        armv7l|armv6l) echo arm ;;
        *) die "不支持的架构: $(uname -m)" ;;
    esac
}
ARCH="$(detect_arch)"

# ---- 当前版本 ----
CURRENT_VER="$("$AGENT_BIN" --version 2>/dev/null | awk '{print $NF}')"
[ -n "$CURRENT_VER" ] || die "读不到当前版本"
log "当前版本: v${CURRENT_VER} (架构: ${ARCH})"

# ---- 目标版本 ----
latest_tag() {
    # 先走 GitHub API, 失败则跟随 releases/latest 的跳转
    local tag
    tag="$(curl -fsSL --max-time 20 "https://api.github.com/repos/${REPO}/releases/latest" 2>/dev/null \
        | grep '"tag_name"' | head -1 | cut -d'"' -f4)"
    if [ -z "$tag" ]; then
        tag="$(curl -fsSL --max-time 20 -o /dev/null -w '%{url_effective}' \
            "https://github.com/${REPO}/releases/latest" 2>/dev/null | grep -o '[^/]*$')"
    fi
    [ -n "$tag" ] || die "获取最新版本失败, 检查本机能否访问 github.com / api.github.com"
    echo "$tag"
}

if [ -z "$TARGET_TAG" ]; then
    TARGET_TAG="$(latest_tag)"
fi
TARGET_VER="${TARGET_TAG#v}"
log "目标版本: ${TARGET_TAG}"

if [ "$CHECK_ONLY" -eq 1 ]; then
    if [ "$CURRENT_VER" = "$TARGET_VER" ]; then
        log "已是最新版, 无需升级"
    else
        log "有新版本: v${CURRENT_VER} -> ${TARGET_TAG}"
    fi
    exit 0
fi

if [ "$CURRENT_VER" = "$TARGET_VER" ] && [ "$FORCE" -eq 0 ]; then
    log "已是最新版 v${CURRENT_VER}, 无需升级 (想重装一次请加 --force)"
    exit 0
fi

# ---- 下载并校验 ----
ZIP="nezha-agent_linux_${ARCH}.zip"
URL="https://github.com/${REPO}/releases/download/${TARGET_TAG}/${ZIP}"
TMPDIR="$(mktemp -d)"
trap 'rm -rf "$TMPDIR"' EXIT

log "下载 ${ZIP} ..."
curl -fSL --max-time 120 -o "${TMPDIR}/${ZIP}" "$URL" \
    || die "下载失败: $URL"

log "校验 sha256 ..."
curl -fsSL --max-time 30 -o "${TMPDIR}/checksums.txt" \
    "https://github.com/${REPO}/releases/download/${TARGET_TAG}/checksums.txt" \
    || die "下载 checksums.txt 失败"
( cd "$TMPDIR" && grep -F " ${ZIP}" checksums.txt | sha256sum -c - ) \
    || die "sha256 校验失败, 停止升级"

# ---- 解压并预检新二进制 ----
mkdir -p "${TMPDIR}/new"
if command -v unzip >/dev/null; then
    unzip -qq -o "${TMPDIR}/${ZIP}" -d "${TMPDIR}/new" || die "解压失败"
else
    python3 -c "import zipfile; zipfile.ZipFile('${TMPDIR}/${ZIP}').extractall('${TMPDIR}/new')" \
        || die "解压失败 (需要 unzip 或 python3)"
fi
NEW_BIN="${TMPDIR}/new/nezha-agent"
[ -x "$NEW_BIN" ] || die "解压后没找到可执行的 nezha-agent"
NEW_VER="$("$NEW_BIN" --version 2>/dev/null | awk '{print $NF}')"
[ "$NEW_VER" = "$TARGET_VER" ] || die "新二进制版本不对: 期望 ${TARGET_VER}, 实际 ${NEW_VER:-未知}"
chmod +x "$NEW_BIN"
log "新二进制预检通过: v${NEW_VER}"

# ---- 脱离终端 (关键) ----
# 通过哪吒面板终端运行本脚本时, 停掉 agent 会导致终端会话断开,
# 脚本若还连在终端上会被一起杀掉, 走不到后面的替换和重启, 探针就一直掉线。
# 所以在停服务之前, 先把自己用 nohup + setsid 转入后台重跑一次,
# 输出重定向到日志文件, 后台的副本继续完成替换和重启。
# 再次执行时带上 NEZHA_UPGRADE_DETACHED=1, 不再重复脱离。
# 注意: 后台副本会重新下载一次安装包 (约 7MB), 这是刻意为之,
# 为的是让后台执行和前台执行走同一套流程, 避免两套逻辑不一致。
if [ -z "${NEZHA_UPGRADE_DETACHED:-}" ]; then
    UPGRADE_LOG="/var/log/nezha-agent-upgrade.log"
    export NEZHA_UPGRADE_DETACHED=1
    nohup setsid "$0" "${ORIG_ARGS[@]}" > "$UPGRADE_LOG" 2>&1 < /dev/null &
    log "已转入后台执行, 避免面板终端随 agent 停止而中断"
    log "日志: $UPGRADE_LOG"
    log "升级完成后 agent 会自动重新上线, 可用以下命令查看进度:"
    log "  tail -f $UPGRADE_LOG"
    exit 0
fi

# ---- 备份、停服务、替换、启动 ----
BACKUP="${AGENT_BIN}.bak-$(date +%Y%m%d%H%M%S)"
cp -a "$AGENT_BIN" "$BACKUP"
log "旧二进制已备份到: $BACKUP"

restore_and_restart() {
    warn "升级失败, 恢复旧二进制并重启服务..."
    cp -a "$BACKUP" "$AGENT_BIN"
    systemctl start "$SERVICE" >/dev/null 2>&1 || "$AGENT_BIN" service start >/dev/null 2>&1 || true
}

log "停止服务..."
if ! systemctl stop "$SERVICE"; then
    warn "systemctl 停止失败, 改用 agent 自带命令"
    "$AGENT_BIN" service stop || die "停服务失败"
fi

if ! cp -a "$NEW_BIN" "$AGENT_BIN"; then
    restore_and_restart
    die "替换二进制失败"
fi
chmod +x "$AGENT_BIN"

log "启动服务..."
if ! systemctl start "$SERVICE"; then
    warn "systemctl 启动失败, 改用 agent 自带命令"
    "$AGENT_BIN" service start || { restore_and_restart; die "启动服务失败"; }
fi
sleep 3

# ---- 验证 ----
if ! systemctl is-active --quiet "$SERVICE"; then
    restore_and_restart
    die "服务启动后不在运行状态, 已恢复旧版本"
fi
FINAL_VER="$("$AGENT_BIN" --version 2>/dev/null | awk '{print $NF}')"
if [ "$FINAL_VER" != "$TARGET_VER" ]; then
    restore_and_restart
    die "版本验证失败: 期望 ${TARGET_VER}, 实际 ${FINAL_VER:-未知}, 已恢复旧版本"
fi

log "升级完成: v${CURRENT_VER} -> v${FINAL_VER}"
log "服务状态: $(systemctl is-active "$SERVICE")"
log "旧二进制备份在: $BACKUP (确认没问题后可自行删除)"
