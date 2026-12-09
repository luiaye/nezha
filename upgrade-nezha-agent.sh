#!/usr/bin/env bash
# Nezha agent 一键升级脚本 (自动检测架构, 校验 sha256, 失败回滚)
#
# 用法 (请用 systemd-run 包一层跑, 这样脚本在独立的 cgroup 里, 停 agent 杀不到它):
#   curl -fL https://raw.githubusercontent.com/luiaye/nezha/refs/heads/main/upgrade-nezha-agent.sh -o /root/upgrade-nezha-agent.sh
#   systemd-run --unit=nezha-agent-upgrade /bin/bash /root/upgrade-nezha-agent.sh [--check] [--force] [vX.Y.Z]
#
#   --check   只检查版本, 不升级
#   --force   已是最新也重装一次
#   vX.Y.Z    指定升级到某个版本 (默认最新)
#
# 日志: /var/log/nezha-agent-upgrade.log (脱离点之后的输出都在这里)
# 也可以用 journalctl -u nezha-agent-upgrade 看前半段输出。
set -euo pipefail

# 忽略 SIGHUP (面板终端断开时会发 SIGHUP; 再配合外层的 systemd-run, 双保险)
trap '' HUP

AGENT_DIR="/opt/nezha/agent"
BIN_PATH="$AGENT_DIR/nezha-agent"
SERVICE="nezha-agent"
REPO="nezhahq/agent"
UPGRADE_LOG="/var/log/nezha-agent-upgrade.log"

log() { printf '[+] %s\n' "$*"; }
die() { printf '[-] %s\n' "$*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || die "请用 root 运行"
command -v curl >/dev/null || die "缺少 curl"
command -v unzip >/dev/null || command -v python3 >/dev/null || die "缺少 unzip 或 python3"
command -v systemctl >/dev/null || die "缺少 systemctl"

CHECK_ONLY=0
FORCE=0
TARGET_TAG=""

while [ $# -gt 0 ]; do
    case "$1" in
        --check) CHECK_ONLY=1; shift ;;
        --force) FORCE=1; shift ;;
        v*.*.*) TARGET_TAG="$1"; shift ;;
        *) die "未知参数: $1 (用法: $0 [--check] [--force] [vX.Y.Z])" ;;
    esac
done

[ -x "$BIN_PATH" ] || die "找不到 agent 二进制: $BIN_PATH"

# 临时目录提前建好 (取最新版要先把 API 返回存到文件里)
TMPDIR="$(mktemp -d)"
trap 'rm -rf "$TMPDIR"' EXIT

ARCH="$(uname -m)"
case "$ARCH" in
    x86_64) ARCH="amd64" ;;
    aarch64|arm64) ARCH="arm64" ;;
    i386|i686) ARCH="386" ;;
    armv7l|armv6l) ARCH="arm" ;;
    *) die "不支持的架构: $ARCH" ;;
esac

CURRENT_VER="$("$BIN_PATH" --version 2>/dev/null | grep -oE 'v?[0-9]+\.[0-9]+\.[0-9]+' | head -1)"
CURRENT_VER="${CURRENT_VER#v}"
[ -n "$CURRENT_VER" ] || die "无法读取当前版本"
log "当前版本: v${CURRENT_VER} (架构: ${ARCH})"

if [ -z "$TARGET_TAG" ]; then
    # 注意: 不能用 curl ... | grep -m1 ... 的写法, grep -m1 找到后会提前关闭管道,
    # curl 再写就会报 23 号错, 加上 pipefail 会让整个脚本直接退出。
    # 先把 curl 输出存到文件, 再从文件里 grep, 就没有这个问题。
    if curl -fsSL -o "$TMPDIR/api.json" "https://api.github.com/repos/${REPO}/releases/latest"; then
        TARGET_TAG="$(grep -m1 '"tag_name":' "$TMPDIR/api.json" | sed -E 's/.*"([^"]+)".*/\1/')"
    fi
    if [ -z "$TARGET_TAG" ]; then
        TARGET_TAG="$(curl -fsSLI "https://github.com/${REPO}/releases/latest" | grep -i '^location:' | grep -oE 'v[0-9]+\.[0-9]+\.[0-9]+' | head -1)"
    fi
fi
[ -n "$TARGET_TAG" ] || die "无法获取最新版本"
log "目标版本: ${TARGET_TAG}"

if [ "$CHECK_ONLY" -eq 1 ]; then
    if [ "$CURRENT_VER" = "${TARGET_TAG#v}" ]; then log "已是最新版 ${TARGET_TAG}"; else log "可升级: v${CURRENT_VER} -> ${TARGET_TAG}"; fi
    exit 0
fi
if [ "$CURRENT_VER" = "${TARGET_TAG#v}" ] && [ "$FORCE" -eq 0 ]; then
    log "已是最新版 ${TARGET_TAG}, 无需升级 (想重装一次请加 --force)"
    exit 0
fi

# ---- 下载、校验、解压、预检 (前台) ----
cd "$TMPDIR"

ZIP="nezha-agent_linux_${ARCH}.zip"
log "下载 ${ZIP} ..."
curl -fL -o "$ZIP" "https://github.com/${REPO}/releases/download/${TARGET_TAG}/${ZIP}"
curl -fsSL -o checksums.txt "https://github.com/${REPO}/releases/download/${TARGET_TAG}/checksums.txt"

log "校验 sha256 ..."
# checksums.txt 里 hash 和文件名之间可能是 1 个或 2 个空格, 文件名前面还可能有个 * (二进制模式),
# 所以不能写死成双空格 grep。用 awk 按最后一个字段比对文件名, 再按标准格式输出给 sha256sum。
awk -v f="$ZIP" '{name=$NF; sub(/^\*/, "", name); if (name == f) print $1"  "name}' checksums.txt > sha256.txt
[ -s sha256.txt ] || die "在 checksums.txt 里找不到 ${ZIP} 的校验值"
sha256sum -c sha256.txt

if command -v unzip >/dev/null; then
    unzip -o -q "$ZIP"
else
    python3 -c "import zipfile; zipfile.ZipFile('$ZIP').extractall('.')"
fi

NEW_BIN="$TMPDIR/nezha-agent"
[ -x "$NEW_BIN" ] || die "解压后找不到 nezha-agent"
chmod +x "$NEW_BIN"

NEW_VER="$("$NEW_BIN" --version 2>/dev/null | grep -oE 'v?[0-9]+\.[0-9]+\.[0-9]+' | head -1)"
NEW_VER="${NEW_VER#v}"
[ "$NEW_VER" = "${TARGET_TAG#v}" ] || die "新二进制版本不符: 期望 ${TARGET_TAG}, 实际 v${NEW_VER}"
log "新二进制预检通过: ${TARGET_TAG}"

# ---- 脱离终端 (把输出转到日志文件, 直接往下继续执行) ----
# 外层已经用 systemd-run 放到独立单元里, 这里只是再把输出转到日志, 方便查看。
log "继续执行, 输出转到日志: $UPGRADE_LOG (终端断开也不影响)"
{
    echo "[+] 当前版本: v${CURRENT_VER} (架构: ${ARCH})"
    echo "[+] 目标版本: ${TARGET_TAG}"
    echo "[+] 继续执行, 终端断开也不影响"
} >> "$UPGRADE_LOG"
exec >> "$UPGRADE_LOG" 2>&1 < /dev/null

# ---- 备份、停服务、替换、启动 ----
restore_and_restart() {
    log "恢复旧二进制并重启服务..."
    cp -f "$BACKUP_BIN" "$BIN_PATH" || true
    systemctl start "$SERVICE" || nezha-agent service start || true
}

TS="$(date +%Y%m%d%H%M%S)"
BACKUP_BIN="$AGENT_DIR/nezha-agent.bak-$TS"
log "旧二进制已备份到: $BACKUP_BIN"
cp -f "$BIN_PATH" "$BACKUP_BIN"

log "停止服务..."
systemctl stop "$SERVICE" || nezha-agent service stop || true
sleep 1

log "替换二进制..."
cp -f "$NEW_BIN" "$BIN_PATH"
chmod +x "$BIN_PATH"

log "启动服务..."
if systemctl start "$SERVICE" || nezha-agent service start; then
    sleep 2
    if systemctl is-active --quiet "$SERVICE"; then
        FINAL_VER="$("$BIN_PATH" --version 2>/dev/null | grep -oE 'v?[0-9]+\.[0-9]+\.[0-9]+' | head -1)"
        log "升级完成: v${CURRENT_VER} -> ${FINAL_VER:-$TARGET_TAG}"
        log "服务状态: $(systemctl is-active "$SERVICE")"
        log "旧二进制备份在: $BACKUP_BIN (确认没问题后可自行删除)"
        exit 0
    fi
fi
log "服务启动失败或状态异常, 正在回滚..."
restore_and_restart
sleep 2
if systemctl is-active --quiet "$SERVICE"; then
    log "已回滚到旧版本并重启成功"
else
    log "回滚后服务仍未启动, 请手动检查: systemctl status $SERVICE"
fi
exit 1
