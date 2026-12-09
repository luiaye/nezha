#!/usr/bin/env bash
# Nezha agent 一键升级脚本
# 自动检测架构、校验 SHA256、升级失败时回滚
#
# 用法：
#   curl -fL https://raw.githubusercontent.com/luiaye/nezha/refs/heads/main/upgrade-nezha-agent.sh \
#     -o /root/upgrade-nezha-agent.sh
# 直接运行（自动交给独立 systemd 任务，适用于面板终端）：
#   bash <(curl -Ls https://raw.githubusercontent.com/luiaye/nezha/refs/heads/main/upgrade-nezha-agent.sh)
#   bash <(curl -Ls https://raw.githubusercontent.com/luiaye/nezha/refs/heads/main/upgrade-nezha-agent.sh) vX.Y.Z
#
# 保存后直接运行：
#   bash /root/upgrade-nezha-agent.sh [--check] [--force] [vX.Y.Z]
#
#   --check   只检查版本，不升级
#   --force   已是最新时也重新安装
#   vX.Y.Z    指定版本，默认检查最新版本
#
# 日志：/var/log/nezha-agent-upgrade.log

# 将完整主体定义为函数：即使来自不可回放的管道，也能导出完整脚本。
nezha_upgrade_main() {
set -Eeuo pipefail
trap '' HUP

AGENT_DIR="/opt/nezha/agent"
BIN_PATH="${AGENT_DIR}/nezha-agent"
SERVICE="nezha-agent"
REPO="nezhahq/agent"
UPGRADE_LOG="/var/log/nezha-agent-upgrade.log"

CHECK_ONLY=0
FORCE=0
TARGET_TAG=""

TMPDIR=""
BACKUP_BIN=""
REPLACEMENT_STARTED=0
UPGRADE_SUCCEEDED=0

log() {
    printf '[+] %s\n' "$*"
}

die() {
    printf '[-] %s\n' "$*" >&2
    exit 1
}

version_from_binary() {
    local output
    output="$("$1" --version 2>/dev/null || true)"
    printf '%s\n' "$output" |
        grep -oE 'v?[0-9]+\.[0-9]+\.[0-9]+' |
        head -n 1 || true
}

rollback() {
    local status="${1:-1}"

    if [[ "$REPLACEMENT_STARTED" -eq 1 && "$UPGRADE_SUCCEEDED" -eq 0 ]]; then
        log "升级未完成，尝试恢复旧二进制..."

        if [[ -n "$BACKUP_BIN" && -f "$BACKUP_BIN" ]]; then
            local rollback_tmp="${BIN_PATH}.rollback.$$"

            if cp -p -- "$BACKUP_BIN" "$rollback_tmp" &&
                mv -f -- "$rollback_tmp" "$BIN_PATH"; then
                if systemctl start "$SERVICE"; then
                    sleep 2
                    if systemctl is-active --quiet "$SERVICE"; then
                        log "已恢复旧版本并成功启动服务"
                    else
                        log "旧二进制已恢复，但服务未正常运行；请检查：systemctl status $SERVICE"
                    fi
                else
                    log "旧二进制已恢复，但服务启动失败；请检查：systemctl status $SERVICE"
                fi
            else
                rm -f -- "$rollback_tmp"
                log "恢复旧二进制失败；请手动检查：$BACKUP_BIN"
            fi
        else
            log "找不到可用的旧版本备份"
        fi
    fi

    if [[ -n "$TMPDIR" && -d "$TMPDIR" ]]; then
        rm -rf -- "$TMPDIR"
    fi

    return "$status"
}

on_exit() {
    local status=$?
    trap - EXIT
    rollback "$status"
    if [[ "${NEZHA_UPGRADE_WORKER:-0}" == 1 &&
          "${BASH_SOURCE[0]}" == /var/tmp/nezha-agent-upgrade.????????/upgrade.sh ]]; then
        rm -f -- "${BASH_SOURCE[0]}"
        rmdir -- "${BASH_SOURCE[0]%/*}" 2>/dev/null || true
    fi
    exit "$status"
}
trap on_exit EXIT

[[ "$(id -u)" -eq 0 ]] || die "请用 root 运行"
command -v curl >/dev/null 2>&1 || die "缺少 curl"
command -v unzip >/dev/null 2>&1 || die "缺少 unzip"
command -v sha256sum >/dev/null 2>&1 || die "缺少 sha256sum"
command -v systemctl >/dev/null 2>&1 || die "缺少 systemctl"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --check)
            CHECK_ONLY=1
            shift
            ;;
        --force)
            FORCE=1
            shift
            ;;
        v[0-9]*.[0-9]*.[0-9]*)
            [[ -z "$TARGET_TAG" ]] || die "只能指定一个目标版本"
            TARGET_TAG="$1"
            shift
            ;;
        *)
            die "未知参数：$1（用法：$0 [--check] [--force] [vX.Y.Z]）"
            ;;
    esac
done

# --check 不停止服务，可直接运行。实际变更必须脱离面板终端的 cgroup。
if [[ "$CHECK_ONLY" -eq 0 && "${NEZHA_UPGRADE_WORKER:-0}" != 1 ]]; then
    command -v systemd-run >/dev/null 2>&1 || die "缺少 systemd-run"
    command -v flock >/dev/null 2>&1 || die "缺少 flock"
    STAGE_DIR="$(mktemp -d /var/tmp/nezha-agent-upgrade.XXXXXXXX)"
    chmod 0700 "$STAGE_DIR"
    # 导出已完整解析的函数，不重读 /dev/fd 管道，也不再次下载可能变化的远端内容。
    if ! { printf '#!/usr/bin/env bash\n'; declare -f nezha_upgrade_main; printf '\nnezha_upgrade_main "$@"\n'; } > "$STAGE_DIR/upgrade.sh" ||
        ! bash -n "$STAGE_DIR/upgrade.sh"; then
        rm -rf -- "$STAGE_DIR"
        die "保存或校验独立任务脚本失败"
    fi
    chmod 0700 "$STAGE_DIR/upgrade.sh"
    RUN_UNIT="nezha-agent-upgrade-${STAGE_DIR##*.}"
    WORKER_ARGS=()
    [[ "$FORCE" -eq 0 ]] || WORKER_ARGS+=(--force)
    [[ -z "$TARGET_TAG" ]] || WORKER_ARGS+=("$TARGET_TAG")
    if ! systemd-run --collect --unit="$RUN_UNIT" \
        /usr/bin/env NEZHA_UPGRADE_WORKER=1 \
        /bin/bash "$STAGE_DIR/upgrade.sh" "${WORKER_ARGS[@]}"; then
        rm -rf -- "$STAGE_DIR"
        die "独立升级任务启动失败"
    fi
    log "已提交独立任务：${RUN_UNIT}.service（不代表已完成）"
    log "查看进度：journalctl -fu ${RUN_UNIT}.service"
    log "替换阶段日志：${UPGRADE_LOG}"
    exit 0
fi

if [[ "$CHECK_ONLY" -eq 0 ]]; then
    command -v flock >/dev/null 2>&1 || die "缺少 flock"
    exec 9>/run/lock/nezha-agent-upgrade.lock
    flock -n 9 || die "已有升级或降级任务正在运行，请勿重复提交"
fi

[[ -x "$BIN_PATH" ]] || die "找不到 agent 二进制：$BIN_PATH"

TMPDIR="$(mktemp -d)"
ARCH="$(uname -m)"

case "$ARCH" in
    x86_64) ARCH="amd64" ;;
    aarch64|arm64) ARCH="arm64" ;;
    i386|i686) ARCH="386" ;;
    armv7l|armv6l) ARCH="arm" ;;
    *) die "不支持的架构：$ARCH" ;;
esac

CURRENT_VER="$(version_from_binary "$BIN_PATH")"
CURRENT_VER="${CURRENT_VER#v}"
[[ -n "$CURRENT_VER" ]] || die "无法读取当前版本"
log "当前版本：v${CURRENT_VER}（架构：${ARCH}）"

if [[ -z "$TARGET_TAG" ]]; then
    if curl -fsSL \
        -o "$TMPDIR/api.json" \
        "https://api.github.com/repos/${REPO}/releases/latest"; then
        TARGET_TAG="$(
            sed -nE 's/.*"tag_name":[[:space:]]*"([^"]+)".*/\1/p' \
                "$TMPDIR/api.json" |
                head -n 1
        )"
    fi

    if [[ -z "$TARGET_TAG" ]]; then
        TARGET_TAG="$(
            curl -fsSLI "https://github.com/${REPO}/releases/latest" |
                grep -i '^location:' |
                grep -oE 'v[0-9]+\.[0-9]+\.[0-9]+' |
                head -n 1 || true
        )"
    fi
fi

[[ "$TARGET_TAG" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] ||
    die "无法获取有效版本号：${TARGET_TAG:-空}"

log "目标版本：${TARGET_TAG}"

if [[ "$CHECK_ONLY" -eq 1 ]]; then
    if [[ "$CURRENT_VER" == "${TARGET_TAG#v}" ]]; then
        log "已是最新版 ${TARGET_TAG}"
    else
        log "可升级：v${CURRENT_VER} -> ${TARGET_TAG}"
    fi
    exit 0
fi

if [[ "$CURRENT_VER" == "${TARGET_TAG#v}" && "$FORCE" -eq 0 ]]; then
    log "已是最新版 ${TARGET_TAG}，无需升级（重装请加 --force）"
    exit 0
fi

cd "$TMPDIR"

ZIP="nezha-agent_linux_${ARCH}.zip"
RELEASE_URL="https://github.com/${REPO}/releases/download/${TARGET_TAG}"

log "下载 ${ZIP} ..."
curl -fL --retry 3 --retry-delay 2 -o "$ZIP" "${RELEASE_URL}/${ZIP}"
curl -fsSL --retry 3 --retry-delay 2 \
    -o checksums.txt "${RELEASE_URL}/checksums.txt"

log "校验 SHA256 ..."
awk -v file="$ZIP" '
    {
        name = $NF
        sub(/^\*/, "", name)
        if (name == file) {
            print $1 "  " name
            count++
        }
    }
    END {
        if (count != 1) exit 1
    }
' checksums.txt > sha256.txt ||
    die "checksums.txt 中未找到唯一的 ${ZIP} 校验值"

sha256sum -c sha256.txt

unzip -o -q "$ZIP"

NEW_BIN="$TMPDIR/nezha-agent"
[[ -f "$NEW_BIN" ]] || die "解压后找不到 nezha-agent"
chmod +x "$NEW_BIN"

NEW_VER="$(version_from_binary "$NEW_BIN")"
NEW_VER="${NEW_VER#v}"
[[ "$NEW_VER" == "${TARGET_TAG#v}" ]] ||
    die "新二进制版本不符：期望 ${TARGET_TAG}，实际 ${NEW_VER:-无法读取}"

log "新二进制预检通过：${TARGET_TAG}"

# 将后续输出写入日志，便于通过 journalctl 或日志文件查看。
{
    printf '[+] 当前版本：v%s（架构：%s）\n' "$CURRENT_VER" "$ARCH"
    printf '[+] 目标版本：%s\n' "$TARGET_TAG"
    printf '[+] 日志文件：%s\n' "$UPGRADE_LOG"
} >> "$UPGRADE_LOG"
exec >> "$UPGRADE_LOG" 2>&1 < /dev/null

TS="$(date +%Y%m%d%H%M%S)"
BACKUP_BIN="${AGENT_DIR}/nezha-agent.bak-${TS}"

log "备份当前二进制到：${BACKUP_BIN}"
cp -p -- "$BIN_PATH" "$BACKUP_BIN"

log "停止服务..."
systemctl stop "$SERVICE"
sleep 1

log "替换二进制..."
REPLACEMENT_STARTED=1
NEW_BIN_TMP="${AGENT_DIR}/.nezha-agent.new.$$"
cp -- "$NEW_BIN" "$NEW_BIN_TMP"
chmod 0755 "$NEW_BIN_TMP"
mv -f -- "$NEW_BIN_TMP" "$BIN_PATH"

log "启动服务..."
if systemctl start "$SERVICE"; then
    sleep 2
    if systemctl is-active --quiet "$SERVICE"; then
        FINAL_VER="$(version_from_binary "$BIN_PATH")"
        log "升级完成：v${CURRENT_VER} -> ${FINAL_VER:-$TARGET_TAG}"
        log "服务状态：$(systemctl is-active "$SERVICE")"
        log "旧二进制备份：${BACKUP_BIN}"
        UPGRADE_SUCCEEDED=1
        exit 0
    fi
fi

die "服务启动失败或状态异常"
}

nezha_upgrade_main "$@"
