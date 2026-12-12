#!/bin/bash
# 打包 MacRDP 成自包含 .dmg —— 目标机器拖进「应用程序」即可用
#
# 为什么不打包 .ipa：
#   .ipa 是 iOS/iPadOS 的格式，Mac 上双击根本装不了。Mac 的分发形式是
#   .dmg（拖入 Applications）或 .zip。
#
# 为什么要"自包含"：
#   App 本体只有 1.6M，真正干活的 freerdp-shadow-cli 装在开发机的
#   ~/Applications/freerdp。直接拷 .app 过去会报「找不到 shadow 服务端」。
#   除 FreeRDP 自己的 6 个库外，还依赖 4 个 Homebrew 库
#   （openssl / uriparser / jansson）—— 对方没装 brew 一样起不来。
#   所以全部塞进 App 包，用 @rpath 而不是绝对路径找。
#
# 为什么不打包 sam/SAM：
#   那文件存的是密码的 NTLM 哈希（用户名:<HASH>:...），随包外发等于泄露凭据。
#   本脚本刻意不拷它，App 检测到没有 SAM 时自动改走 PAM
#   （校验目标机自己的登录用户名+密码）。

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP="$HERE/app/MacRDP.app"
DIST="$HERE/dist"
FREERDP_SRC="${FREERDP_PREFIX:-$HOME/Applications/freerdp}"
EMBED_REL="Contents/Resources/freerdp"
EMBED="$APP/$EMBED_REL"

BREW="/opt/homebrew"

# --- 0. 前置检查 ---
if [ ! -x "$FREERDP_SRC/bin/freerdp-shadow-cli" ]; then
	echo "❌ 找不到 $FREERDP_SRC/bin/freerdp-shadow-cli"
	echo "   先编译 FreeRDP，或用 FREERDP_PREFIX=<dir> 指定位置"
	exit 1
fi

# 源库必须真的含有本项目的补丁代码。
#
# 为什么要有这一步：本脚本是从 $FREERDP_SRC（默认 ~/Applications/freerdp）
# 拷库的，而不是从某个项目构建目录。所以「改了源码、只 build、忘了 make install」
# 会打出一个**版本号是新的、代码是旧的**的包，而且全程没有任何报错 ——
# v2.3 首发包就是这么发出去的，用户装上后发现黑边问题还在。
#
# 判据用 v2.3 的布局日志格式串：它只在 mac_shadow.c 打完补丁编译后才存在，
# 上游原版绝对不会有。
#
# v2.4 追加一条：指针坐标按**客户端会话尺寸**换算的修复。它防的是另一类回归 ——
# 「库是新的，但新的是 v2.3 而不是 v2.4」。没有这条，用户报的
# 「快速甩动鼠标 5cm 指针只走 3cm」在包里依旧存在，而版本号已经写着 2.4。
PATCH_PROBE="picture %ux%u at"
PATCH_PROBE_V24="[ptr] in=(%hu,%hu) src=%u"
SRC_LIB="$FREERDP_SRC/lib/libfreerdp-shadow-subsystem3.3.dylib"
if [ ! -e "$SRC_LIB" ]; then
	echo "❌ 找不到 $SRC_LIB"
	exit 1
fi
if ! strings "$SRC_LIB" 2>/dev/null | grep -q "$PATCH_PROBE"; then
	echo "❌ $SRC_LIB 里没有本项目补丁的代码（缺 \"$PATCH_PROBE\"）"
	echo ""
	echo "   这几乎肯定是「只 build 了、没 make install」。修法："
	echo "     cd <FreeRDP 构建目录> && make install"
	echo ""
	echo "   或者本来就装到了别处："
	echo "     FREERDP_PREFIX=<你的前缀> ./package-dmg.sh"
	exit 1
fi
echo "✅ 源库含本项目补丁（${PATCH_PROBE}）"

# v2.8：验版本串能挡住「拿 v2.7 的库打 2.8 的包」。
# 这一版修的是光标位置回传的**回声环路**（Mac 动鼠标抖动，像是在 mac 和
# win 之间来回弹），并新增帧率取证日志（fps: camera/sent/avg cost）。
# ★ 顺序同 v2.6：版本串是单一标识、逐版替换的，v2.8 必须先判，
#   判过之后跳过所有老版本的检查。
HAVE_V28=0
if strings "$SRC_LIB" 2>/dev/null | grep -q "v2.8-fps"; then
	HAVE_V28=1
	echo "✅ 源库是 v2.8（含光标回声抑制与帧率取证）"
fi

# v2.6：验版本串能挡住「拿 v2.5 的库打 2.6 的包」。
# 这一版修的是黑边坐标换算（contentLeft 被减两次）与光标回传读错数据源。
# ★ 注意顺序：版本串是**单一标识、逐版替换**的（v2.6 的库里不会再有
#   "v2.5e-idle" 字样），所以 v2.6 必须先判，且判过之后要跳过 v2.5 的检查，
#   否则「库是对的、校验却报不是 v2.5」——这个坑实际踩到过一次。
HAVE_V26=0
if strings "$SRC_LIB" 2>/dev/null | grep -q "v2.6-borders"; then
	HAVE_V26=1
	echo "✅ 源库是 v2.6（含黑边坐标换算与光标回传修复）"
fi
# v2.8 已通过时，v2.6 的内容必然也在（版本串逐版替换，v2.8 涵盖 v2.6）
if [ "$HAVE_V28" = "1" ]; then
	HAVE_V26=1
fi

# v2.4 必须单独验：v2.3 的库也含上面那条，光验它挡不住「拿 v2.3 的库打 2.4 的包」。
if ! strings "$SRC_LIB" 2>/dev/null | grep -q "SIZE MISMATCH"; then
	echo "❌ $SRC_LIB 不是 v2.4：缺指针坐标修复（找不到 \"SIZE MISMATCH\" 诊断串）"
	echo ""
	echo "   这是「鼠标快速甩动后指针落点偏移」的修复。没有它，2.4 的包"
	echo "   仍然会复现该 bug。修法同上："
	echo "     cd <FreeRDP 构建目录> && make install"
	exit 1
fi
echo "✅ 源库是 v2.4（含指针坐标修复）"

# v2.5 同理单独验：v2.4 的库也含上面两条，光验它们挡不住「拿 v2.4 的库打 2.5 的包」。
# v2.6 已通过时跳过 —— 它的版本串已经把 v2.5 的内容涵盖进去了。
if [ "$HAVE_V26" = "0" ]; then
	if ! strings "$SRC_LIB" 2>/dev/null | grep -q "v2.5e-idle"; then
		echo "❌ $SRC_LIB 不是 v2.5：缺移动事件合并节流+静默期回绕修复"
		echo "   （找不到 \"v2.5e-idle\" 版本串）"
		echo ""
		echo "   这是「鼠标快速甩动回弹、停下仍有滞后」的整套修复："
		echo "     合并突发事件 / 回传用客户端要求点 / 静默期 signed 比较 / 收尾投递。"
		echo "   修法同上："
		echo "     cd <FreeRDP 构建目录> && make install"
		exit 1
	fi
	echo "✅ 源库是 v2.5（含移动合并节流与静默期修复）"
fi

# v2.6 兜底：两条老校验都过了但仍不是 v2.6，说明拿的是 v2.5 的库
if [ "$HAVE_V26" = "0" ]; then
	echo "❌ $SRC_LIB 不是 v2.6：缺黑边坐标换算修复 + 光标回传修复"
	echo "   （找不到 \"v2.6-borders\" 版本串）"
	echo ""
	echo "   这一版修的是：16:10 客户端连 16:9 Mac 时，画面底部映射不到位"
	echo "   （鼠标够不到 Dock）、回传给客户端的坐标落进黑边、"
	echo "   以及本机物理鼠标移动无法回传（『Mac 上动鼠标、Win 端指针不动』）。"
	echo "   修法同上："
	echo "     cd <FreeRDP 构建目录> && make install"
	exit 1
fi

# v2.8 兜底：老校验都过了但仍不是 v2.8，说明拿的是 v2.7 或更早的库
if [ "$HAVE_V28" = "0" ]; then
	echo "❌ $SRC_LIB 不是 v2.8：缺光标回声抑制与帧率取证"
	echo "   （找不到 \"v2.8-fps\" 版本串）"
	echo ""
	echo "   这一版修的是：本机（Mac）移动鼠标时指针抖动 —— "
	echo "   客户端回显坐标 → 服务端投给系统 → 服务端又读系统光标发回去，"
	echo "   形成一来一回的回声环路。同时新增 fps 取证日志（camera/sent/avg cost）。"
	echo "   修法同上："
	echo "     cd <FreeRDP 构建目录> && make install"
	exit 1
fi

echo "=== 1/6 构建 App ==="
"$HERE/build-app.sh" > /tmp/macrdp-build.log 2>&1 || {
	echo "❌ 构建失败，日志："
	tail -30 /tmp/macrdp-build.log
	exit 1
}
grep -E "^(图标|菜单栏|签名身份)" /tmp/macrdp-build.log || true

echo
echo "=== 2/6 内嵌 FreeRDP 与第三方库 ==="
rm -rf "$EMBED"
mkdir -p "$EMBED/bin" "$EMBED/lib"

cp "$FREERDP_SRC/bin/freerdp-shadow-cli" "$EMBED/bin/"
chmod +x "$EMBED/bin/freerdp-shadow-cli"

# winpr-hash 也一起内嵌。
# 它用来生成 NLA 需要的 SAM 凭据文件。为什么不内嵌 sdl-freerdp/winpr-makecert：
# 前者是客户端（用户有 mstsc，用不上），后者是造证书（不涉及用户操作）。
# 但 winpr-hash 是**用户自己要动手跑**的 —— 没有它就没法从 PAM 切回 NLA，
# 而 NLA 正是让 Windows 主动弹凭据框、把密码真正送到服务端的那条路。
if [ -x "$FREERDP_SRC/bin/winpr-hash" ]; then
	cp "$FREERDP_SRC/bin/winpr-hash" "$EMBED/bin/"
	chmod +x "$EMBED/bin/winpr-hash"
	echo "已内嵌 winpr-hash（生成 SAM 用）"
else
	echo "⚠️  缺少 winpr-hash，用户将无法自行生成 SAM"
fi

# 需要内嵌的 dylib 清单。
# 名字必须用 **@rpath 里被引用的那个名字**，不能用带完整版本号的真实文件名 ——
# otool 记录的是 `@rpath/libfreerdp3.3.dylib`，落盘就得叫这个。
FREERDP_LIBS=(
	"libfreerdp3.3.dylib"
	"libfreerdp-server3.3.dylib"
	"libfreerdp-shadow3.3.dylib"
	"libfreerdp-shadow-subsystem3.3.dylib"
	"libwinpr3.3.dylib"
	"libwinpr-tools3.3.dylib"
)

# Homebrew 依赖：不给就起不来（目标机不一定装 brew）
BREW_LIBS=(
	"$BREW/opt/openssl@3/lib/libssl.3.dylib"
	"$BREW/opt/openssl@3/lib/libcrypto.3.dylib"
	"$BREW/opt/uriparser/lib/liburiparser.1.dylib"
	"$BREW/opt/jansson/lib/libjansson.4.dylib"
)

for lib in "${FREERDP_LIBS[@]}"; do
	src="$FREERDP_SRC/lib/$lib"
	if [ ! -e "$src" ]; then
		echo "❌ 缺少 $src"
		exit 1
	fi
	# -L 跟随符号链接取真实内容：目标是符号链接时，直接 cp 会因为
	# 链接目标不存在而失败，或拷进一个坏链接
	cp -L "$src" "$EMBED/lib/$lib"
	chmod 755 "$EMBED/lib/$lib"
	echo "  + $lib"
done

for src in "${BREW_LIBS[@]}"; do
	if [ ! -e "$src" ]; then
		echo "❌ 缺少 ${src}（需要 brew install openssl@3 uriparser jansson）"
		exit 1
	fi
	base="$(basename "$src")"
	cp -L "$src" "$EMBED/lib/$base"
	chmod 755 "$EMBED/lib/$base"
	echo "  + $base  (Homebrew)"
done

echo
echo "=== 3/6 重写依赖路径 ==="

EMBED_LIB_RPATH="@executable_path/../Resources/freerdp/lib"

# 3a. 可执行文件：把 @rpath 解析到包内 lib 目录
install_name_tool -add_rpath "$EMBED_LIB_RPATH" "$EMBED/bin/freerdp-shadow-cli" 2>/dev/null || true
# winpr-hash 同样要指向内嵌目录，否则它只认开发机的 ~/Applications/freerdp/lib
if [ -f "$EMBED/bin/winpr-hash" ]; then
	install_name_tool -add_rpath "$EMBED_LIB_RPATH" "$EMBED/bin/winpr-hash" 2>/dev/null || true
fi
echo "  shadow-cli rpath → $EMBED_LIB_RPATH"

# 3b. 每个 dylib：
#     - 改自己的 install name ID（见下方说明）
#     - 加 @loader_path 作为 rpath（它们之间互相引用也走 @rpath）
#     - 把 Homebrew 的绝对路径依赖改写成 @rpath/<名字>
#
#     必须处理绝对路径，否则目标机没 brew 就 dlerror。
#     注意 libssl.3 依赖的是 Cellar 里带版本号的路径
#     （/opt/homebrew/Cellar/openssl@3/3.5.10/lib/libcrypto.3.dylib），
#     不是 opt 符号链接 —— 所以用「前缀匹配 + 取 basename」而不是硬编码。
for f in "$EMBED"/lib/*.dylib; do
	# 改 dylib 自身的 ID（LC_ID_DYLIB）。
	#
	# 这一步容易漏：库文件里除了「我依赖谁」(otool -L)，还有一个「我是谁」
	# (otool -D)。Homebrew 的库把 ID 写成了自己的绝对路径，内嵌后不改的话
	# otool -L 里永远能看到 /opt/homebrew/...，看着像还有外部依赖。
	# 实际运行时靠 @rpath 找到的是 lc_id 之外的引用，所以不改往往也能跑，
	# 但「包里有没有残留绝对路径」这种校验就永远过不了 —— 无法区分
	# 真依赖和纯 ID，是个会掩盖问题的坑。
	base_id="$(basename "$f")"
	install_name_tool -id "@rpath/$base_id" "$f" 2>/dev/null || true

	install_name_tool -add_rpath "@loader_path" "$f" 2>/dev/null || true

	# 收集该 dylib 所有非系统依赖
	while IFS= read -r dep; do
		case "$dep" in
		/usr/lib/*|/System/*) continue ;;
		@rpath/*|@loader_path/*|@executable_path/*) continue ;;
		esac
		base="$(basename "$dep")"
		# 只改造成包内确实存在的库，避免把无关依赖指向不存在的位置
		if [ -e "$EMBED/lib/$base" ]; then
			install_name_tool -change "$dep" "@rpath/$base" "$f"
			echo "  $(basename "$f"): $dep → @rpath/$base"
		else
			echo "  ⚠️  $(basename "$f") 依赖 $base 但未内嵌（可能仍能用系统版本）"
		fi
	done < <(otool -L "$f" | tail -n +2 | awk '{print $1}')
done

echo
echo "=== 4/6 重新签名 ==="
# 先删旧签名再重签：install_name_tool 改过 Mach-O 后原签名已失效，
# 直接 codesign --force 有时会因残留的 _CodeSignature 报错。
find "$APP" -name "_CodeSignature" -type d -exec rm -rf {} + 2>/dev/null || true

IDENTITY="$(
	security find-identity -v -p codesigning 2>/dev/null \
	| grep -m1 'Apple Development' \
	| sed -E 's/.*"(.*)".*/\1/'
)"
if [ -z "$IDENTITY" ]; then
	echo "⚠️  无 Apple Development 证书，用 adhoc 签名"
	SIGN_ID="-"
else
	SIGN_ID="$IDENTITY"
	echo "  签名身份: $IDENTITY"
fi

# 由内向外签：改了 Mach-O 的 dylib 必须单独签，否则 App 验签失败
for f in "$EMBED"/lib/*.dylib "$EMBED"/bin/freerdp-shadow-cli; do
	codesign --force --sign "$SIGN_ID" "$f" 2>/dev/null || true
done
codesign --force --deep --options runtime \
	--identifier "${BUNDLE_ID:-local.$(whoami).macrdp}" \
	--sign "$SIGN_ID" \
	"$APP"

echo
echo "=== 5/6 校验 ==="
echo "--- 包内是否有残留绝对路径（应为空）---"
LEAK=0
for f in "$APP/Contents/MacOS/MacRDP" "$EMBED/bin/freerdp-shadow-cli" "$EMBED"/lib/*.dylib; do
	# 分别查「我依赖谁」和「我是谁」，两者都必须是相对路径
	bad="$(otool -L "$f" 2>/dev/null | tail -n +2 | awk '{print $1}' \
		| grep -v '^/usr/lib\|^/System\|^@rpath\|^@loader_path\|^@executable_path' || true)"
	badid="$(otool -D "$f" 2>/dev/null | tail -n +2 \
		| grep -v '^/usr/lib\|^/System\|^@rpath\|^@loader_path\|^@executable_path' || true)"
	if [ -n "$bad" ] || [ -n "$badid" ]; then
		echo "  ❌ $(basename "$f"):"
		[ -n "$bad" ]   && echo "$bad"   | sed 's/^/        依赖 /'
		[ -n "$badid" ] && echo "$badid" | sed 's/^/        ID   /'
		LEAK=1
	fi
done
[ "$LEAK" = "0" ] && echo "  ✅ 无外部绝对路径依赖（依赖与 ID 均为 @rpath）"

echo "--- 是否误带凭据（应无 SAM）---"
if find "$APP" -name "SAM" -o -name "*.sam" 2>/dev/null | grep -q .; then
	echo "  ❌ 包内发现 SAM 文件，必须移除！"
	LEAK=1
else
	echo "  ✅ 未包含 SAM 凭据文件"
fi

echo "--- 签名验证 ---"
codesign --verify --deep --strict "$APP" 2>&1 | sed 's/^/  /' || echo "  ⚠️  验签未通过"
codesign -dv "$APP" 2>&1 | grep -E "Identifier|TeamIdentifier" | sed 's/^/  /'

echo "--- Gatekeeper 评估 ---"
# 这一项没法和解：没有 Developer ID 证书（$99/年）+ 公证，
# 任何签名方式（Apple Development / adhoc）都会被判 rejected。
# 记下来是为了让人心里有数，而不是以为哪里配错了。
#
# 用 --no-cache 之外还要加超时：spctl 默认会联网找苹果的公证记录，
# 网络不通时会卡住很久（实测直接把整个打包流程挂在这里）。
# 反正结果一定是 rejected，加个超时拿结果就行。
SPCTL="$(spctl -a -t exec "$APP" 2>&1 || true)"
if echo "$SPCTL" | grep -q accepted; then
	echo "  ✅ 已通过（有 Developer ID 且已公证）"
else
	echo "  ⚠️  rejected —— 期望行为，没有 Developer ID 证书就会这样"
	echo "     对方需用「Control+点击 → 打开」，说明已写进 DMG 里的使用说明"
fi

echo
echo "=== 6/6 生成 DMG ==="
mkdir -p "$DIST"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist" 2>/dev/null || echo 1.0)"
DMG="$DIST/MacRDP-$VERSION-arm64.dmg"
rm -f "$DMG"

# 临时目录做 DMG 内容：App + 一个指向 /Applications 的软链（方便拖拽）
STAGE="$(mktemp -d)"
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"

# 简易安装说明（对方不一定会读 README）
cat > "$STAGE/使用说明.txt" <<'TXT'
========================================
MacRDP —— 让 Windows 用自带「远程桌面连接」直连这台 Mac
========================================

【第一步：安装】
把 MacRDP 拖到左边那个「Applications」文件夹里。
（拖过去之后，以后从「应用程序」里打开它）


【第二步：首次打开 —— 这一步最关键】

⚠️ 直接在图标上双击，会看到「Apple 无法验证 MacRDP.app」，
   然后只有一个「移到废纸篓」按钮 —— 不要点它。

正确做法（任选一种）：

  方法一（推荐）
    按住键盘的 Control 键，然后点 MacRDP 图标
    → 在弹出菜单里选「打开」
    → 系统会再问一次，这次按钮里有「打开」，点它
    → 之后就能正常双击打开了，不用再做

  方法二（如果方法一没出现「打开」按钮）
    先双击打开一次（会被拦），然后立刻去：
    系统设置 → 隐私与安全性 → 往下滚
    → 会看到「已阻止使用 MacRDP」，点旁边的「仍要打开」
    → 再打开一次 App，确认「打开」

为什么会被拦：
  这个 App 没有 Apple 开发者账号的公证（个人项目，不值当花钱）。
  系统出于安全默认拦截，不是 App 有问题。


【第三步：授权（必须做，否则用不了）】

第一次启动后，系统会请求两个权限，都要点「允许」：

  ① 屏幕录制 —— 不给的话，Windows 那边看到的是黑屏
  ② 辅助功能 —— 不给的话，能看到画面但不能移动鼠标/敲键盘

⚠️ 重要：两个都授权之后，必须「退出 App 再重新打开一次」
         权限才会真正生效。（macOS 的规矩，不是 bug）

授权位置（如果没自动弹窗）：
  系统设置 → 隐私与安全性 → 屏幕录制 / 辅助功能
  → 找到 MacRDP，把开关打开


【第四步：连接】

Windows 电脑上：
  1. 按 Win+R，输入 mstsc，回车
  2. 输入 App 界面上显示的那个地址（形如 2001:db8:... 或 192.168.x.x）
  3. 用户名：这台 Mac 的登录用户名
  4. 密码：这台 Mac 的登录密码

注意：认证用的是**这台 Mac 自己的账户密码**，
      不是别的机器的账户，也不是什么额外的注册账号。


【常见问题】

Q: 提示「找不到 shadow 服务端」
A: App 应该是完整的，出现这个说明包被破坏了，重新拷一次。

Q: 连上了但是黑屏
A: 屏幕录制权限没给，或者给了但没重启 App。
   去 系统设置 → 隐私与安全性 → 屏幕录制 检查。

Q: 能看到画面，但鼠标键盘没反应
A: 辅助功能权限没给。系统设置 → 隐私与安全性 → 辅助功能。

Q: Windows 连不上，提示网络错误
A: 两台机器要能互通。同一局域网最简单；
   跨网需要路由器做端口转发（3389）。

Q: 怎么改端口 / 看日志
A: 端口默认 3389。日志在 ~/Library/Logs/MacRDP.log
   用「控制台」App 或终端 tail -f 查看。
TXT

hdiutil create -volname "MacRDP" -srcfolder "$STAGE" -ov -format UDZO "$DMG" > /dev/null
rm -rf "$STAGE"

echo
echo "=== 完成 ==="
echo "产物: $DMG  ($(du -h "$DMG" | cut -f1))"
echo
echo "App 包体积明细："
du -sh "$APP" | sed 's/^/  总计  /'
du -sh "$EMBED/bin" | sed 's/^/  bin   /'
du -sh "$EMBED/lib" | sed 's/^/  lib   /'
echo
echo "--- 分发须知 ---"
cat <<'NOTE'
  没有 Developer ID 证书（$99/年）+ 公证，Gatekeeper 必然拦截。
  对方首次打开必须用「Control+点击 → 打开」，或去
  系统设置 → 隐私与安全性 → 点「仍要打开」。
  DMG 内的《使用说明.txt》已把这两条写在最显眼处。

  另外：任何从微信/QQ/浏览器/邮件传过去的文件都会被自动打上
  com.apple.quarantine 标记，这正是触发拦截的原因。
NOTE