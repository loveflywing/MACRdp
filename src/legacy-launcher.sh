#!/bin/bash
# MacRDP —— 把 FreeRDP shadow server 包装成一个有稳定身份的 .app
#
# 为什么要包一层：
#   TCC 判断屏幕录制/辅助功能权限时，看的是「发起请求的进程属于哪个 App」。
#   直接跑 CLI 时它继承终端的授权，换个地方启动就失效；
#   包成 .app 并签名后，权限绑定到这个 bundle id，重新编译也不会丢。

set -u

CONTENTS="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"   # .../Contents
APP_ROOT="$(dirname "$CONTENTS")"                             # .../MacRDP.app
PROJECT="$(dirname "$(dirname "$APP_ROOT")")"                 # .../mac-rdp

FREERDP_PREFIX="${FREERDP_PREFIX:-$HOME/Applications/freerdp}"
SHADOW_BIN="$FREERDP_PREFIX/bin/freerdp-shadow-cli"

export DYLD_LIBRARY_PATH="$FREERDP_PREFIX/lib:${DYLD_LIBRARY_PATH:-}"

# 帧率：ScreenCaptureKit 向系统索取的速率
export FREERDP_SHADOW_FPS="${FREERDP_SHADOW_FPS:-60}"
# 在途帧数：小=低延迟，大=高吞吐
export FREERDP_SHADOW_GFX_FRAMES_IN_FLIGHT="${FREERDP_SHADOW_GFX_FRAMES_IN_FLIGHT:-6}"
# 跟随客户端切换本机分辨率（变量名必须是 FREERDP_SHADOW_MAC_RESIZE，少 _MAC 无效）
export FREERDP_SHADOW_MAC_RESIZE="${FREERDP_SHADOW_MAC_RESIZE:-1}"

PORT="${PORT:-3389}"
BITRATE="${BITRATE:-80000}"
LOG="$HOME/Library/Logs/MacRDP.log"

# NLA 凭据库：mstsc 只有看到 NLA 才会在连接前弹凭据框
SAM_FILE="${SAM_FILE:-$PROJECT/sam/SAM}"

mkdir -p "$(dirname "$LOG")"

if [ ! -x "$SHADOW_BIN" ]; then
	echo "找不到 ${SHADOW_BIN}，请先编译 FreeRDP" | tee -a "$LOG" >&2
	exit 1
fi

if [ ! -f "$SAM_FILE" ]; then
	echo "缺少凭据文件 ${SAM_FILE}" | tee -a "$LOG" >&2
	echo "生成：${FREERDP_PREFIX}/bin/winpr-hash -u $(whoami) -p '你的密码' -f sam -v 1 > ${SAM_FILE}" | tee -a "$LOG" >&2
	exit 1
fi

echo "===== $(date '+%Y-%m-%d %H:%M:%S') MacRDP 启动 (端口 ${PORT}, ${FREERDP_SHADOW_FPS}fps, NLA) =====" >> "$LOG"

# exec：让这个进程直接变成 shadow server，
# 从而保留 .app 的签名身份，TCC 才会认到正确的 App。
exec "$SHADOW_BIN" \
	/port:"$PORT" \
	"/bind-address:[::],0.0.0.0" \
	+auth \
	/sec:nla \
	/sam-file:"$SAM_FILE" \
	+gfx \
	-gfx-avc420 \
	-gfx-avc444 \
	+gfx-progressive \
	-gfx-planar \
	-gfx-rfx \
	-nsc \
	/codec:h264:rate-control:vbr,h264:bitrate:"$BITRATE",h264:qp:26 \
	/may-view \
	/may-interact \
	/log-level:INFO >> "$LOG" 2>&1