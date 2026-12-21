#!/bin/sh
# refresh-runtime.sh — 面板「一键更新」后的后台依赖收敛（v1.0.1.2 新增）
#
# 背景：一键更新为「下载 fpk → 解包覆盖 → 重启」的快速路径，代码经 editable 安装立即生效，
# 但 venv 中的依赖仍是旧版本——新代码 + 旧依赖期间网关可能因缺失 import 启动失败。
# 本脚本由 monitor 在解包完成后 detached 拉起（不阻塞重启），把 venv 依赖升级到与
# hermes-src 匹配的版本；期间网关若启动失败由 monitor 看门狗自动重试，依赖就绪后收敛。
#
# 用法: refresh-runtime.sh [APP_DIR] [DATA_DIR] [VAR_DIR]
#       默认 fnOS 标准路径，可在无 TRIM_* 环境下直接运行（monitor spawn 时显式传参）。
set -u

APP_DIR="${1:-${TRIM_APPDEST:-/var/apps/hermes-agent}}"
DATA_DIR="${2:-${TRIM_PKGHOME:-${APP_DIR}/home}/data}"
VAR_DIR="${3:-${TRIM_PKGVAR:-/vol1/@appdata/hermes-agent}}"
LOG_FILE="${VAR_DIR}/info.log"

log_msg() {
    msg="$(date '+%Y-%m-%d %H:%M:%S') - [refresh-runtime] $1"
    echo "$msg" >> "${LOG_FILE}" 2>/dev/null || true
}

VENV_DIR="${DATA_DIR}/venv"
HERMES_SRC="${APP_DIR}/hermes-src"
HERMES="${VENV_DIR}/bin/hermes"
UV="${DATA_DIR}/bin/uv"

# 单实例锁：并发触发（连续多次一键更新）时后到的直接退出
LOCK="${VAR_DIR}/refresh-runtime.lock"
if [ -e "${LOCK}" ] && kill -0 "$(cat "${LOCK}" 2>/dev/null)" 2>/dev/null; then
    log_msg "another refresh is already running, exit"
    exit 0
fi
echo $$ > "${LOCK}" 2>/dev/null || true
trap 'rm -f "${LOCK}" 2>/dev/null' EXIT

log_msg "=== background runtime refresh start (pid $$) ==="
[ -x "${UV}" ] || { log_msg "uv not found at ${UV}, abort"; exit 0; }
[ -f "${APP_DIR}/config/bootstrap/hermes-version.env" ] || { log_msg "hermes-version.env missing, abort"; exit 0; }
# shellcheck disable=SC1090
. "${APP_DIR}/config/bootstrap/hermes-version.env"
# shellcheck disable=SC1090
. "${APP_DIR}/config/bootstrap/hermes-runtime.sh"

# 已一致则秒级退出（包内重建版：pyproject 注入的 HERMES_VERSION 未变，依赖无需动）
if hermes_runtime_matches; then
    log_msg "runtime already matches ${HERMES_VERSION}, nothing to do"
    exit 0
fi

log_msg "refreshing hermes runtime to ${HERMES_VERSION} (background, non-blocking)"
if install_hermes_runtime; then
    ln -sf "${UV}" "${VENV_DIR}/bin/uv" 2>/dev/null || true
    rm -f "${VAR_DIR}/hermes_version.txt" 2>/dev/null || true
    log_msg "runtime refreshed to ${HERMES_VERSION}; gateway picks it up on next restart"
else
    log_msg "WARNING: runtime refresh failed — gateway keeps current deps; app-center upgrade will retry"
fi
log_msg "=== background runtime refresh end ==="
