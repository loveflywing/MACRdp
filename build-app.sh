#!/bin/bash
# 构建 MacRDP.app —— SwiftUI 界面 + 内嵌 FreeRDP shadow server
#
# 为什么用 SwiftUI 而不是继续用 bash 启动器：
#   服务需要可控的启停、状态展示、日志查看，这些没有 GUI 就只能敲命令。
#   TCC 权限绑定 App 身份（bundle id + 签名），所以 GUI 父进程 spawn 的子进程
#   依然继承屏幕录制与辅助功能授权 —— 已实测验证。

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP="$HERE/app/MacRDP.app"
MACOS_DIR="$APP/Contents/MacOS"
RES_DIR="$APP/Contents/Resources"
BIN="$MACOS_DIR/MacRDP"
SRC="$HERE/src"
ASSETS="$HERE/assets"

echo "=== 构建 MacRDP ==="

rm -rf "$APP"
mkdir -p "$MACOS_DIR" "$RES_DIR"

# --- 图标 ---
# 注意脚本开头会 rm -rf 整个 App 包，图标必须在这里重新拷入，
# 否则每编译一次图标就丢一次。
if [ -f "$ASSETS/AppIcon.icns" ]; then
	cp "$ASSETS/AppIcon.icns" "$RES_DIR/AppIcon.icns"
	echo "图标：AppIcon.icns ($(du -h "$ASSETS/AppIcon.icns" | cut -f1))"
else
	echo "⚠️  缺少 assets/AppIcon.icns，将使用系统默认图标"
fi

# 菜单栏 template 图标：纯黑 + alpha，系统按明暗主题自动反色
for f in MacRDPStatusBarTemplate.png "MacRDPStatusBarTemplate@2x.png"; do
	if [ -f "$ASSETS/$f" ]; then
		cp "$ASSETS/$f" "$RES_DIR/$f"
	fi
done
[ -f "$RES_DIR/MacRDPStatusBarTemplate.png" ] && echo "菜单栏图标：MacRDPStatusBarTemplate"

# --- Info.plist ---
# bundle id 用当前用户名拼，避免所有人装出来都是同一个标识。
# 为什么不用固定值：bundle id 是 TCC（屏幕录制授权）的绑定身份，
# 两台机器用同一个 id 又都装了，系统层面容易混淆；带上用户名天然唯一。
# 可用 BUNDLE_ID 环境变量覆盖。
BUNDLE_ID="${BUNDLE_ID:-local.$(whoami).macrdp}"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleExecutable</key>
	<string>MacRDP</string>
	<key>CFBundleIdentifier</key>
	<string>${BUNDLE_ID}</string>
	<key>CFBundleName</key>
	<string>MacRDP</string>
	<key>CFBundleDisplayName</key>
	<string>MacRDP</string>
	<key>CFBundlePackageType</key>
	<string>APPL</string>
	<key>CFBundleIconFile</key>
	<string>AppIcon</string>
	<key>CFBundleIconName</key>
	<string>AppIcon</string>
	<key>CFBundleShortVersionString</key>
	<string>2.9.13</string>
	<key>CFBundleVersion</key>
	<string>24</string>
	<key>LSMinimumSystemVersion</key>
	<string>26.0</string>
	<key>NSHighResolutionCapable</key>
	<true/>
	<key>NSSupportsAutomaticGraphicsSwitching</key>
	<true/>
	<key>NSHumanReadableCopyright</key>
	<string>FreeRDP shadow server for macOS</string>
</dict>
</plist>
PLIST

# --- 编译 ---
echo "编译 Swift 源码…"
swiftc \
	-O \
	-target arm64-apple-macosx26.0 \
	-sdk "$(xcrun --show-sdk-path)" \
	-framework AppKit \
	-framework SwiftUI \
	-o "$BIN" \
	"$SRC/main.swift" \
	"$SRC/ServerController.swift" \
	"$SRC/ContentView.swift"

# --- 签名 ---
IDENTITY="$(
	security find-identity -v -p codesigning 2>/dev/null \
	| grep -m1 'Apple Development' \
	| sed -E 's/.*"(.*)".*/\1/'
)"

if [ -z "$IDENTITY" ]; then
	echo "⚠️  没找到 Apple Development 证书，改用 adhoc 签名"
	echo "   注意：adhoc 的 cdhash 每次编译都变，TCC 授权会反复失效"
	SIGN_ID="-"
else
	echo "签名身份: $IDENTITY"
	SIGN_ID="$IDENTITY"
fi

codesign --force --deep --options runtime \
	--identifier "$BUNDLE_ID" \
	--sign "$SIGN_ID" \
	"$APP"

echo
echo "bundle id: $BUNDLE_ID"

echo
echo "=== 签名结果 ==="
codesign -dv "$APP" 2>&1 | grep -E 'Identifier|Authority|TeamIdentifier' || true

# --- 图标缓存 ---
# Dock / Finder 会按「bundle 路径 + 版本」缓存图标。替换 AppIcon.icns 后如果不换版本号，
# 缓存里那份旧的（可能来自坏素材）会继续显示，表现为「文件明明是对的，Dock 里却是坏的」。
# 见 README「素材里的两个坑」——原始素材的 128@2x 切片只有右半幅，缓存住就是这个样子。
if [ "${REFRESH_DOCK:-0}" = "1" ]; then
	echo
	echo "刷新 Dock 图标缓存…"
	killall Dock 2>/dev/null || true
	sleep 1
	echo "Dock 已重启"
else
	echo
	echo "提示：若 Dock 里图标显示异常（如只有右半幅），执行"
	echo "      REFRESH_DOCK=1 ./build-app.sh   或   killall Dock"
fi

echo
echo "=== 完成 ==="
echo "启动：open $APP"
echo "日志：tail -f ~/Library/Logs/MacRDP.log"