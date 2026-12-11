#!/bin/bash
# 在这台 Mac 上启动 FreeRDP shadow server（命令行版）。
#
# Windows 端用系统自带的 mstsc 连接，输入这台 Mac 的账户密码即可，
# 不需要任何外部账号（不像 ToDesk 要注册登录）。
#
# 图形界面版见 build-app.sh（推荐），这个脚本用于调试或不想要 GUI 的场景。

set -u

# FreeRDP 安装位置。用 FREERDP_PREFIX 覆盖。
FREERDP_PREFIX="${FREERDP_PREFIX:-$HOME/Applications/freerdp}"
export DYLD_LIBRARY_PATH="${FREERDP_PREFIX}/lib:${DYLD_LIBRARY_PATH:-}"

if [ ! -x "$FREERDP_PREFIX/bin/freerdp-shadow-cli" ]; then
	echo "找不到 $FREERDP_PREFIX/bin/freerdp-shadow-cli" >&2
	echo "先编译安装 FreeRDP，或用 FREERDP_PREFIX=<目录> 指定位置" >&2
	exit 1
fi

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ScreenCaptureKit 向系统索取的帧率。默认 60。
export FREERDP_SHADOW_FPS="${FREERDP_SHADOW_FPS:-60}"
# GFX 管道同时在途的帧数。值小=延迟低，值大=吞吐高。
export FREERDP_SHADOW_GFX_FRAMES_IN_FLIGHT="${FREERDP_SHADOW_GFX_FRAMES_IN_FLIGHT:-6}"
# 客户端改变分辨率时，本机显示器跟着切；断开后自动还原。
# ★ 变量名必须是 FREERDP_SHADOW_MAC_RESIZE（mac_shadow.c 里的 MAC_SHADOW_RESIZE_ENV 就是这个）。
#   写成 FREERDP_SHADOW_RESIZE 不会报错，只是完全无效 —— 表现是「远端分辨率变了，
#   画面仍是 Mac 原始分辨率，四周一圈黑边」。
export FREERDP_SHADOW_MAC_RESIZE="${FREERDP_SHADOW_MAC_RESIZE:-1}"

PORT="${PORT:-3389}"
# 码率（kbit/s）。4K60 桌面内容静态时远低于此值，动态才吃满。
BITRATE="${BITRATE:-80000}"

SAM_FILE="${SAM_FILE:-$HERE/sam/SAM}"

# ── 认证方式 ────────────────────────────────────────────────
#
# 有 SAM 文件 → 走 NLA（校验 SAM 里的 NTLM 哈希）
# 没有 SAM   → 走 PAM（校验本机登录用户名 + 密码）
#
# 两者的实际区别（踩过的坑，别被帮助文本误导）：
#
#   帮助里说「要 PAM 就加 -sec-nla」是**反的**。看 shadow_client.c 的逻辑：
#     if (authentication && !(NlaSecurity || ExtSecurity))
#         subsystem->Authenticate(...)   ← PAM 回调只在这里被调用
#   即：开了 NLA 就进不去 PAM 分支。正确对应是 /sec:tls 才对应用 PAM。
#
#   那为什么下面默认还是用 NLA？因为 **mstsc 的弹窗行为**：
#   NLA 下 mstsc 会在连接前主动弹凭据框；/sec:tls 下它可能直接拿当前
#   Windows 账户静默登录（密码为空），服务端拒绝且不提示输入密码，
#   用户只看到「登录失败」莫名其妙。
#
#   所以：
#     · 想用 mstsc 默认体验  → 生成个 SAM，走 NLA
#     · 不想落任何凭据文件  → 走 PAM，但客户端要显式填用户名密码
#       （mstsc 里勾"始终询问凭据"，或命令行 /u: /p:）

if [ -f "$SAM_FILE" ]; then
	AUTH_ARGS=(/sec:nla /sam-file:"$SAM_FILE")
	MODE="NLA（${SAM_FILE}）"
else
	AUTH_ARGS=(/sec:tls)
	MODE="PAM（本机登录账户）"
fi

echo "认证方式：$MODE" >&2
echo "监听端口：$PORT" >&2
if [ ! -f "$SAM_FILE" ]; then
	cat >&2 <<EOF

提示：没有找到 ${SAM_FILE}，因此改走 PAM。
      客户端需要用「这台 Mac 的登录用户名 + 密码」认证。

      想改成 NLA（mstsc 体验更好，会主动弹凭据框），生成一个 SAM：
        mkdir -p "$(dirname "${SAM_FILE}")"
        "${FREERDP_PREFIX}/bin/winpr-hash" -u "$(whoami)" -p '你的密码' -f sam -v 1 > "${SAM_FILE}"
        chmod 600 "$SAM_FILE"

      ⚠️ SAM 里存的是密码的 NTLM 哈希，等同于密码，不要提交到 git、
         不要发给别人。

EOF
fi

exec "$FREERDP_PREFIX/bin/freerdp-shadow-cli" \
	/port:"${PORT}" \
	"/bind-address:[::],0.0.0.0" \
	+auth \
	"${AUTH_ARGS[@]}" \
	+gfx \
	-gfx-avc420 \
	-gfx-avc444 \
	+gfx-progressive \
	-gfx-planar \
	-gfx-rfx \
	-nsc \
	/codec:h264:rate-control:vbr,h264:bitrate:"${BITRATE}",h264:qp:26 \
	/may-view \
	/may-interact \
	/log-level:INFO