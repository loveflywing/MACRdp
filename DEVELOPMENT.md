# MacRDP 开发笔记

> **这份文档记录的是踩坑过程，不是使用手册。**
> 想装起来用请回 [README.md](README.md)。这里能查到的是：某个参数为什么是那个值、
> 某个报错到底什么意思、某个方案试过但为什么放弃。

## 已完成的部分

- FreeRDP **3.34.2** 已编译安装到 `~/Applications/freerdp`（本文后续路径均以此为例）
- 编译参数：`WITH_SERVER=ON`、`WITH_SHADOW=ON`、`WITH_APPLE_VIDEOTOOLBOX=ON`
- H.264 编码走 **Apple VideoToolbox 硬件媒体引擎**（`WITH_GFX_H264=ON`）
- 采集走 **ScreenCaptureKit**，`server/shadow/Mac/` 官方后端

### 改过两处源码（都是为了突破 30fps 硬编码）

原版把帧率写死在两个地方，任何命令行参数都改不了：

| 文件 | 原值 | 改成 |
|---|---|---|
| `server/shadow/Mac/mac_shadow.c` | `#define MAC_SHADOW_FPS 30` | 读环境变量 `FREERDP_SHADOW_FPS`，上限 240 |
| `server/shadow/shadow_encoder.c` | `encoder->maxFps = 32` ×2 | 读同一环境变量，上限 240 |

这是自适应帧率的天花板，不改的话编码器永远不会超过 32fps。

## 实测验证结果

回环测试（Mac 连自己）走通了整条链路：

| 环节 | 证据 |
|---|---|
| 采集初始化 | `mac_shadow_subsystem_init: sharing display 2 (0 of 1)` |
| 音频采集 | `239040 frames captured`（证明 SCStream 真的在出样本） |
| TLS 协商 | `Negotiated [SSL] security`，socket `ESTABLISHED` |
| 数据实际传输 | `netstat -anv` 显示 **146,988 字节**已从服务端发出 |
| 客户端解码 | `nsc_init_neon_int` 初始化，客户端 CPU 10~15% |
| **认证（正确密码）** | 客户端推进到 `CONNECTION_STATE_FINALIZATION_CLIENT_GRANTED_CONTROL`，无 auth failure |
| **认证（错误密码）** | `mac_shadow_pam_authenticate: login as 'longjing' failed: authentication error` |

---

## 认证：必须用 NLA + SAM（这段改过两次，以这里为准）

### 为什么不能用 `/sec:tls`

`/sec:tls` 关掉 NLA 后，PAM 确实能被调用，**认证本身能过**（服务端日志能看到 PAM 校验结果）。
但 Windows 的 mstsc 在无 NLA 时会：

1. **不弹凭据框** —— 静默使用当前 Windows 登录账户
2. 密码字段为空 → 服务端收到 `user=NULL, password=NULL`
3. 服务端 `mac_shadow_pam_authenticate` 第一行 `if (!user || !password) return -1;` 直接拒绝
4. 用户看到的是 `未启用身份验证，并且远程计算机需要启用身份验证`（0x0）

日志特征：有 `client authentication failure: -1`，但**没有** `login as 'xxx' failed`
（因为根本没走到密码比对那一步）。

### 正确做法：`/sec:nla` + `/sam-file`

NLA 是 mstsc 弹凭据框的唯一前提。SAM 文件补齐 NLA 所需的凭据库。

生成 SAM（v1 格式，密码换成你的 Mac 登录密码）：

```bash
winpr-hash -u longjing -p '你的密码' -f sam -v 1 > sam/SAM
chmod 600 sam/SAM
```

输出形如 `longjing:::e6d7496621ab761ee3494a49fe3395a7:::`，即
`用户名:域名:LM哈希:NT哈希:...`，域名留空表示任意域都匹配。

> ⚠️ **必须用 `-v 1`**。`-v 2` 生成的是 NTOWFv2（NTLMv2 哈希，公式含用户名和域名），
> 与 SAM 库所需的 NTOWFv1（纯 `MD4(UTF16LE(password))`）不是一回事，
> 用 v2 会导致正确密码也被判 `LOGON_FAILURE`。

### 实测验证（双向）

| 测试 | 服务端结果 |
|---|---|
| 正确密码 `1290` | `Client from ... is activated`，`authentication failure` 计数 **0** |
| 错误密码 | `ntlm_read_AuthenticateMessage: MIC verification failed`<br>→ `STATUS_LOGON_FAILURE 0xc000006d`<br>→ `transport_accept_nla: client authentication failure` |

### 代价与注意

- 密码哈希（不是明文）落盘在 `sam/SAM`，权限 600
- **改 Mac 登录密码后必须重新生成 SAM**，否则连不上
- 这是换取"mstsc 原生弹凭据框"的必要代价

## 待你手动完成的两件事

### 1. 授予辅助功能权限（必须，否则只能看不能操作）

系统设置 → 隐私与安全性 → **辅助功能** → 添加并勾选：

```
/Users/longjing/WorkBuddy/2026-12-10-02-14-56/mac-rdp/app/MacRDP.app
```

> 授权对象是 **App**，不是裸 CLI。因为启动的是 App 内的启动器，
> TCC 按 App 身份记账。授权裸 CLI 在这里不生效。

当前日志会持续警告：
```
no permission to control the computer: the clients can only watch.
```

屏幕录制权限已正常（启动日志中 `no permission to record the screen` 计数为 0），无需额外操作。

### 2. 在 Windows 上连一次

```powershell
# 先测连通性
ping -6 2001:db8:d805:98::ffff
Test-NetConnection -ComputerName 2001:db8:d805:98::ffff -Port 3389
```

然后 `mstsc` 输入 `2001:db8:d805:98::ffff`，用户名密码填这台 Mac 的开机账户
（用户名 `longjing`，密码是你的登录密码）。

连接时 **mstsc 会先弹出凭据框**（因为服务端开了 NLA），填：

- 用户名：`longjing`
- 密码：你的 Mac 登录密码

> mstsc 的**命令行没有 `/p` 密码参数**，只有 `/v:` 地址和 `/u:` 用户名。
> 密码只能通过弹框或 Windows 凭据管理器传入，这是微软的接口限制。

## 权限：这是整个项目最容易踩的坑

### 症状

同一个脚本，在不同地方启动，结果完全不同：

| 启动方式 | 屏幕录制权限 |
|---|---|
| 从 WorkBuddy / 某些已授权进程派生 | ✅ 通过 |
| 从 Terminal 直接 `./run-shadow.sh` | ❌ `no permission to record the screen` |
| `launchctl load` | ❌ 同上 |

### 原因

macOS 的 TCC 授权绑定在**进程的父链**上，不是脚本或二进制本身。终端没被授予屏幕录制权限，所以从终端派生的任何进程都拿不到。

更麻烦的是：`freerdp-shadow-cli` 原本是 **adhoc（链接器临时）签名**，没有稳定身份。这意味着即使你在系统设置里手动授权了它，下次重新编译 cdhash 一变，授权记录当场失效。

### 解法：包成签名的 .app

已经做好了：`app/MacRDP.app`

```bash
./build-app.sh          # 重新签名（自动找 Apple Development 证书）
open app/MacRDP.app     # 启动
```

签名后 TCC 认的是 `local.longjing.macrdp` + `TeamIdentifier=AZ2N7H4L3H`，
身份固定，重新编译 FreeRDP 也不会丢授权。

**实测验证**：签名后的 App 启动，`no permission to record the screen` 这条错误**完全消失**，
端口正常监听，客户端连接后服务端发出 **146,988 字节**。

### 首次启动要做的事

系统设置 → 隐私与安全性，勾选 **MacRDP**：

- **屏幕与系统音频录制** — 必需，否则连上看不到画面
- **辅助功能** — 必需，否则只能看不能操作

日志：`tail -f ~/Library/Logs/MacRDP.log`

---

## 启动方式

### 方式一：App（推荐）

```bash
open ~/WorkBuddy/2026-12-10-02-14-56/mac-rdp/app/MacRDP.app
```

### 方式二：命令行脚本

```bash
cd /Users/longjing/WorkBuddy/2026-12-10-02-14-56/mac-rdp
./run-shadow.sh
```

⚠️ 命令行方式能否拿到屏幕录制权限，取决于你用的终端有没有被授权。
如果报 `no permission to record the screen`，就改用 App 方式。

两种方式共用同一批环境变量：

| 变量 | 默认 | 说明 |
|---|---|---|
| `FREERDP_SHADOW_FPS` | 60 | 采集与编码帧率上限 |
| `FREERDP_SHADOW_GFX_FRAMES_IN_FLIGHT` | 2 | 在途帧数，小=低延迟，大=高吞吐 |
| `FREERDP_SHADOW_MAC_RESIZE` | 1 | 跟随客户端切换本机分辨率（注意有 `_MAC`，写错不报错但无效） |
| `PORT` | 3389 | 监听端口 |
| `BITRATE` | 80000 | 码率 kbit/s |

## 开机自启（launchd）

**plist 已写好**：`local.longjing.macrdp.launcher.plist`，通过 `open -a` 拉起 App，
这样屏幕录制权限才认到 `local.longjing.macrdp` 这个稳定身份。

### 为什么 label 叫 `.launcher` 而不是 `local.longjing.macrdp`

因为它不能和 App 的 bundle identifier 同名。两者重名时，LaunchServices 为运行中的 App
创建的 `application.local.longjing.macrdp.<pid>.<tid>` job 会占用命名空间，
LaunchAgent 用同名字注册直接被拒（`Bootstrap failed: 5: Input/output error`）。

### 安装方式

```bash
cp ~/WorkBuddy/2026-12-10-02-14-56/mac-rdp/local.longjing.macrdp.launcher.plist \
   ~/Library/LaunchAgents/
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/local.longjing.macrdp.launcher.plist
```

卸载：

```bash
launchctl bootout gui/$(id -u)/local.longjing.macrdp.launcher
```

日志：`~/Library/Logs/MacRDP-launchd.log` 和 `~/Library/Logs/MacRDP.log`

> ⚠️ **必须在真实终端里执行**。实测在受限沙箱环境（如某些 IDE 内置终端）里，
> 连 `launchctl bootstrap` 一个只跑 `/bin/date` 的最简 plist 都会报
> `Bootstrap failed: 5: Input/output error` —— 那是环境没有向 GUI 域写入的权限，
> 不是配置问题。用 macOS 自带的「终端」App 执行即可。

## 已知限制

- **码率**：VideoToolbox 的 H.264 编码器把 profile 写死为 `Baseline_AutoLevel`（代码注释说为了兼容所有 RDP 客户端）。Baseline 不支持 B 帧，压缩效率比 High profile 低 15~25%。4K60 下码率会比理论值高一些。
- **色彩转换在 CPU 上**：BGRA→I420 是纯 C 实现（`WITH_YUV=OFF`）。4K60 时这会占一部分 CPU。若成为瓶颈，可装 libyuv 后开 `WITH_YUV=ON`（但 Homebrew 没有这个包，需自行编译）。
- **`WITH_VERBOSE_WINPR_ASSERT=ON`**：这是默认值，会带来少量运行时开销。日志里那条 `[runtime-check] build options might slow down the application` 就是它。稳定后可关掉重新编译。
- **opus 被关掉**：上游的 CMake 有个 bug——`PkgConfig::opus` 的 include 目录没传播到 `freerdp-codecs` 子 target，导致编译失败。RDP 远程桌面用不到 opus 音频，直接 `-DWITH_OPUS=OFF` 绕过。

## 公网暴露的安全提醒

你现在的应用防火墙是**关闭**状态（`Firewall is disabled`）。直接把 3389 暴露到公网风险很高：

- RDP 扫描器几小时内就会找到
- 暴力破解会持续打你的 Mac 账户
- 建议：装 WireGuard 走隧道，或者至少打开防火墙并限制来源 IP

如果要开防火墙：
```bash
sudo /usr/libexec/ApplicationFirewall/socketfilterfw --setglobalstate on
sudo /usr/libexec/ApplicationFirewall/socketfilterfw --add /Users/longjing/Applications/freerdp/bin/freerdp-shadow-cli
```

## 网络现状

- Mac 公网 IPv6：`2001:db8:d805:98::ffff`（CERNET 教育网段，DHCPv6 已做保留绑定）
- 无公网 IPv4（出口 NAT）
- Mac → 家里（移动）IPv6 实测 **46.7ms，0% 丢包，抖动 ±0.46ms**
- 上行 2.5G / Windows 下行千兆，带宽远超 4K60 所需（约 40~80 Mbps）

注意该 IPv6 带 `deprecated` 标记（RA 的 preferred lifetime 耗尽）。作为服务端接收入站连接不受影响，但如果哪天要改成 Mac 主动向外出站连接（比如走隧道），需要显式绑定源地址。
---

# 图形界面（MacRDP.app）

服务原来是一堆 shell 脚本静默拉起，看不见状态也停不下来。现在包成了原生 SwiftUI 应用，
目标 macOS 26+（Liquid Glass）。

## 构建与运行

```bash
./build-app.sh              # 编译 + 自动签名（Apple Development 证书）
open app/MacRDP.app
```

启动后自动把 shadow server 拉起来（若端口已在监听则直接接管状态）。

## 结构

| 文件 | 职责 |
|---|---|
| `src/main.swift` | AppDelegate、窗口、菜单、退出清理 |
| `src/ServerController.swift` | 进程管理、端口探测、会话统计、日志读取、自启 |
| `src/ContentView.swift` | 界面（Liquid Glass 卡片） |
| `build-app.sh` | 编译 + Info.plist + 签名 |

## 界面设计

- **玻璃卡片**：`glassEffect(.regular, in:)`，背景铺渐变+顶部高光，玻璃才有东西可折射
  （纯色底会让 glassEffect 退化成灰块）
- **主地址大号等宽字体**，IPv6 自动补方括号 `[2001:...]:3389`，直接能粘进 mstsc
- **备用地址**：主地址是 IPv6 时，下面补一行局域网 IPv4，内网直连更快
- **日志面板**展开时窗口自动加高（SwiftUI 改不了 NSWindow，用 NotificationCenter 通知 AppKit）
- 日志做了三层清洗：剥前缀 → 过滤良性噪音 → 连续重复合并成 `×N`

## 踩过的坑（都修了）

### 1. `@State` 编译不过 —— SwiftUI 宏与构建环境

```
error: external macro implementation type 'SwiftUIMacros.StateMacro' could not be found
       swift-plugin-server produced malformed response
```

根因有两层：

- macOS 27 SDK 的 SwiftUICore 里 `State` **同时存在**老结构体 `@propertyWrapper struct State<Value>`
  和新 `macro State()`，名字解析先撞上宏；
- 宏展开需要 `swift-plugin-server` 起一个嵌套的 `sandbox-exec` 沙箱，
  在受限环境里 `sandbox_apply: Operation not permitted`，插件宿主直接起不来。

**解法**：`StateObject`/`ObservedObject`/`Published`/`Binding`/`Environment` 在 SDK 里仍是普通 struct，
只有 `State` 被宏化了。把视图内的临时状态放进一个小 `ObservableObject` 即可，行为等价且不依赖宏：

```swift
final class UIState: ObservableObject {
    @Published var showLog = false
    @Published var copied = false
}
```

### 2. `ifconfig` 路径写错，地址栏永远显示「—」

`/usr/sbin/ifconfig` 不存在（真实路径是 `/sbin/ifconfig`），`Process.run()` 抛错被
`guard ... else { return }` 静默吞掉，界面就一直是破折号。**所有 `try?` + `guard return`
的地方都要小心：它会把「根本没跑起来」伪装成「没有数据」。**

### 3. deprecated 的 IPv6 不能用过滤掉

本机 IPv6 `2001:db8:d805:98::ffff` 带 `deprecated` 标记。第一版过滤条件把它排除了，
于是界面只显示校园网 IPv4 —— 而校园网入站 IPv4 基本被防火墙拦，跨公网根本连不上。
**deprecated 只是「不再用于新建出站连接」，接收入站连接完全正常。**改为降级保留。

### 4. 会话数按 PID 数会翻倍

同一个 shadow 进程在双栈下占两条 TCP 连接（IPv4/IPv6 各一条），按 PID 统计会把
1 个客户端算成 2 个。改成解析 `lsof` 输出的**对端地址**并去重。

### 5. 日志接管道收不到任何输出

`freerdp-shadow-cli` 的 stdout 接到 Pipe 时是块缓冲，攒够 4KB 才 flush，
GUI 一行都收不到。改成让子进程直接写日志文件（等同 shell 的 `>>` 重定向），
GUI 每秒读文件 —— 与 `run-shadow.sh` 的做法一致。

### 6. 「开机启动」开关曾经是假的

第一版手写 LaunchAgent plist 落到 `~/Library/LaunchAgents/`，但**没有 bootstrap，
launchd 根本不会加载它**。界面按「文件存在」判断，于是显示「已开启」而实际不自启。
改用 `SMAppService.mainApp`（macOS 13+ 官方方案），状态直接来自系统，失败还能报出原因。

### 7. 退出 App 会留下孤儿进程

`kill -TERM` 杀 App 时，子进程 shadow 不会跟着死，继续占着 3389 端口，
下次启动就会「接管」到一个控制不了的实例。补 `applicationWillTerminate` → `shutdown()`，
同步 terminate 子进程（超时 0.6s 补 SIGKILL）。清理残留进程也改成按端口精确 kill，
不再用 `pkill -f freerdp-shadow-cli`（会误伤用户的其他实例）。

## 关于帧率

- `FREERDP_SHADOW_FPS=60`：ScreenCaptureKit 采集帧率上限
- `FREERDP_SHADOW_GFX_FRAMES_IN_FLIGHT=6`：GFX 管道在途帧数（默认 8，曾设 2 导致吞吐被卡）
- 编码是 **progressive（纯 CPU）**，不是 H.264 硬件编码 —— 见下节

## 编码格式：为什么不用 H.264 硬件编码

**结论：AVC 全族不可用，progressive 是唯一稳定解。**

| 配置 | 结果 |
|---|---|
| `+gfx-avc444` | 有 `activated`，但黑屏 |
| 仅 `+gfx-avc420` | 连 `activated` 都没有，直接失败 |
| `+gfx-progressive` | **稳定** |

根因：Windows mstsc 在能力协商时返回**空 flags**，而 FreeRDP 的 `avc420` 默认乐观假定为
TRUE（只看客户端有没有发 `AVC_DISABLED` 标志）。于是服务端按 AVC 发 H.264，
客户端解不了 → 黑屏 / 闪退（错误码 `0xd06`，是兜底的 `ERRINFO_OUT_OF_MEMORY`）。

这意味着 VideoToolbox 硬件编码在 mstsc 这条路径上用不上，progressive 走 CPU。
代价是 CPU 占用高一些、帧率略低，但画面完整。

> 如果哪天换了支持 AVC 的客户端（比如 FreeRDP 自己的客户端），可以再把 `-gfx-avc420`
> 改成 `+gfx-avc420` 试试，那时硬件编码就能生效。

---

# 图标资产

矢量源文件由设计稿生成，落在 `assets/`（从 `2026-12-10-16-55-35/export/` 拷入，项目自包含）：

| 文件 | 用途 |
|---|---|
| `assets/AppIcon.icns` | App 图标，含 16→1024 全部 10 个切片（858 网格版，CoreGraphics 重绘） |
| `assets/MacRDPStatusBarTemplate.png` / `@2x` | 菜单栏 template（22/44 px） |
| `assets/macrdp-logo.svg` | 图标的矢量源，改版从这里重出 |
| `assets/macrdp-menubar.svg` | 菜单栏图标的矢量源 |
| `assets/_backup/` | 素材包原始 icns 的存档（含空白切片，仅供追溯，勿用） |
| `tools/make-icon.swift` | 图标渲染器：SVG 路径 → 全套 PNG → icns，不依赖浏览器 |
| `tools/svgpath2cg.py` | SVG path 解析器：机械换算相对贝塞尔，杜绝手抄错误 |

## 为什么必须写进 build-app.sh

构建脚本开头是 `rm -rf "$APP"` —— 整个 App 包会被删掉重建。
把图标手动拷进 `Contents/Resources/` 只能活到下一次编译。
所以 `build-app.sh` 里显式做了两件事：

1. `cp assets/AppIcon.icns → Contents/Resources/`
2. Info.plist 里声明 `CFBundleIconFile` = `AppIcon`（以及 `CFBundleIconName`）

## 验证图标真的生效了

不要靠肉眼瞟 Dock —— 窗口一遮就看不见。直接问 LaunchServices：

```swift
NSWorkspace.shared.icon(forFile: "<app 路径>")
```

图标没生效时只返回极少量 representation 和一个通用占位图；
生效时能列出**从 16×16 到 2048×2048 共 32 个** `NSISIconImageRep`。

## 菜单栏状态项

App 是后台服务型：窗口关了服务还在跑。菜单栏常驻图标让状态一目了然。

- 图标用 **template 素材**（`isTemplate = true`），系统按明暗菜单栏自动反色
- **停止时 `appearsDisabled = true`** → 图标半透明，一眼看出没在共享
- toolTip 显示当前会话数
- 菜单项：打开主窗口 / 开始共享↔停止共享 / 退出

注意 template 图必须**纯黑 + alpha**。我验证过这批素材「最大通道差 = 0」，
是纯黑，可以安全地交给系统反色。若有彩色，浅色菜单栏下会糊成一团。

## 顺带修的并发问题

给 AppDelegate 加菜单栏后编译报了一串：

```
main actor-isolated property '$state' can not be referenced from a nonisolated context
```

两个原因：
- `AppDelegate` 没标 `@MainActor`，而 `ServerController` 标了（AppKit delegate 本就是主线程语义）
- `main.swift` 的**顶层代码在 Swift 6 下是 nonisolated 的**，`AppDelegate()` 初始化过不去

解法：`@MainActor final class AppDelegate` + 入口用 `MainActor.assumeIsolated { }`
（顶层语句本就跑在主线程，这个假设是安全的）。delegate 用
`objc_setAssociatedObject` 强引用住，避免被立即释放。

# 素材里的两个坑（已修，附证据）

用户给的素材包里有 **两个真缺陷**，都会让图标在某些场景下出错，肉眼在 Dock 上一时看不出来。

## 坑一：`icon_128x128.png` 是纯空白图，还有三档只有右半幅

反解原始 `AppIcon.icns` 逐切片量不透明像素占比：

| 切片 | 原始素材 | 说明 |
|---|---|---|
| `icon_128x128.png` | **0.0%** | 完全空白透明，包围盒为空集 |
| `icon_128x128@2x.png` | 47.8% | 包围盒 x:[122,255] —— **只有右半幅有内容** |
| `icon_256x256.png` | 47.8% | 同上，左半 122px 是空的 |
| 其余档 | 87~95% | 正常 |

根因在素材包的 `export_icons.py`：它用 **Edge 无头 `--screenshot` + `--window-size=size,size`**
渲染 SVG。截图尺寸受浏览器视口、默认边距、滚动条影响，`--window-size` 并不能真正
指定输出分辨率，于是 128 档直接截到空白，另几档被按视口偏移切掉了左半。

**教训：无头浏览器截图不能用来生成需要精确像素对齐的图标。** 一档出错，整包
icns 就带病，而 Finder 图标视图 / 快速查看恰好会挑中出错的那档。

## 坑二：底板占 992/1024，比 Apple 官方网格大一圈

原 SVG 的底板是 `rect(16,16,992,992)`，即四周只留 16px。这看着"饱满"，但和系统图标
放一起就露馅。实测系统 App 在 1024 画布下的不透明包围盒：

```
Notes / Mail / Music / Calendar / Photos / Calculator   858×858   边距 83
Safari.app                                              708×938   边距 L158 R158 T58 B28
```

Apple 官方网格是 **底板 858、四周留白 83**（Big Sur 之后所有系统 App 统一）。
用 992 的图标在 Dock 里会显得明显偏大，像个高个子挤在一群正常人里。

修法是渲染时把「底板+符号」整体以画布中心等比缩放到 858 网格，而不是改 SVG
（改 SVG 会破坏符号与底板的相对关系）。

# 重绘方案：tools/make-icon.swift

不再依赖浏览器，直接用 CoreGraphics 按 SVG 的路径数据重绘，输出全套尺寸并组装 icns。

```bash
swiftc -O tools/make-icon.swift -o /tmp/make-icon
/tmp/make-icon --out /tmp/iconout                  # 992 版（忠实 SVG）
/tmp/make-icon --out /tmp/iconout --apple-grid     # 858 网格版（推荐，实际采用）
```

两个关键实现点：

**1. 坐标系只翻一次。** CG 位图原点在左下、SVG 在左上。必须在最外层翻一次，
然后进入 SVG 用户坐标就保持 y-down 语义。内部子变换（`translate(80,70) scale(36)`）
**不要再翻**，否则苹果会上下颠倒（叶子跑到下面）——这个 bug 我踩了。

**2. 镂空用 evenOdd，不用 clear 混合模式。** 苹果轮廓和两个箭头合成一条路径，
用 `fillPath(using: .evenOdd)` 一次填充：箭头与轮廓重叠的区域被扣除，透出底板深灰。
在带渐变底板的上下文里用 `setBlendMode(.clear)` 并不可靠（会把底板一起擦掉成透明）。

产物校验（`q2` 工具统计 alpha）：

```
1024x1024  非透明 68.0%  包围盒 x:[83,940] y:[83,940]   ← 恰好 858，与系统图标一致
 128x128   非透明 68.9%  包围盒 x:[10,117] y:[10,117]   ← 边距 2.2%，等比缩放正确
```

alpha 分布：`0 = 32.0%`、`255 = 67.9%`、中间值仅 `0.11%` —— 边缘是真透明 + 纯抗锯齿，
没有半透明晕圈或描边。

## 一个测量陷阱

统计大尺寸位图的 alpha 时，`CGContext(data: &array)` 把 Swift 数组指针交给 CG，
buffer 可能被重新分配，导致读到脏内存（表现为 1024 档莫名报 7.4%、包围盒铺满）。
**用 `UnsafeMutablePointer.allocate` 显式分配**，或者干脆把图写到磁盘再用
`CGImageSource` 读回，结果才可信。

# SIGTERM 会绕过 applicationWillTerminate

修完图标后测退出清理，测出一个更隐蔽的问题：`kill -TERM` 之后 App 消失了，
但 `freerdp-shadow-cli` 还活着，3389 端口被它一个人占着 —— 下次启动界面会
"接管"到一个控制不了的实例。

原因：**AppKit 默认不接管 SIGTERM / SIGINT / SIGHUP**，进程收到就被系统直接杀掉，
`applicationWillTerminate` 根本不执行，`shutdown()` 自然没跑到。
（`⌘Q` 和菜单"退出"都走 `NSApp.terminate(nil)`，那条路是好的；只有信号路是断的。）

解法是在 `applicationDidFinishLaunching` 里挂信号处理：handler 只做异步安全的事 ——
往主线程投递 block 让 `NSApp.terminate(nil)` 去跑正常退出流程，真正的清理仍在主线程。
顺手把信号恢复默认处理作为兜底，防主线程卡死。

验证（三个检查全过）：

```
pkill -TERM → ✅ App 已退出  ✅ shadow 已随父清理  ✅ 3389 已释放
```

# 坑外之坑：文件修好了，Dock 里还是坏的

换上新 icns 后用户截了张 Dock 图 —— **图标只有右半幅有内容，左半是空的**，
和旧素材的故障特征一模一样。

但这次文件是好的。把 App 包里 icns 的全部切片抽出来挨个量：

```
ic07(128)   68.9%  bbox x:[10,117]   ← 对称，正常
ic08(256)   68.8%  bbox x:[20,235]   ← 对称
ic09(512)   68.3%  bbox x:[41,470]   ← 对称
ic10(1024)  68.0%  bbox x:[83,940]   ← 858 网格正确
ic11/12/13/14 全部 68~74%，全部对称
```

**结论：是 Dock 图标缓存。** 之前那份坏 icns 的 `ic13(128@2x)` / `ic08(256)`
包围盒是 `x:[122,255]`——只有右半幅。Dock 把那个渲染结果缓存住了，替换文件不会自动刷新。
`killall Dock` 之后恢复正常。

## 教训

改图标后**必须重启 Dock**，否则看到的是缓存。判断方法不是看 Dock，而是：

```bash
# 1. 从 App 包里抽出所有切片逐个量（最可靠）
# 2. 检查左右对称性——中线左/右不透明像素数应该几乎相等
#    128pt: 左=55 右=55 (1.00)   256pt: 108/108   512pt: 215/215
```

半幅故障的判据很明确：**包围盒的 minX 明显大于 0 且 maxX 顶到画布右边缘**（如 `x:[122,255]`），
或中线左右像素数比值远离 1。

## 顺带一个误判

排查时我一度怀疑 `DockDoor`（一个第三方 Dock 增强工具，当时正在运行）在篡改图标渲染，
还怀疑 `CFBundleIconName` 指向不存在的 `Assets.car`。两者都不是原因：

- `.icns` 场景下 `CFBundleIconFile` 就够用，`CFBundleIconName` 不要求有 `Assets.car`
- DockDoor 只做预览弹窗，不接管图标绘制

**排查顺序应该是：先量文件本身 → 再量缓存 → 最后才怀疑第三方。**
我这次反过来了，绕了一圈。

# 最要命的一个错：手抄贝塞尔控制点

缓存修好后，用户又指出 **苹果右侧的缺口和我给的图对不上**。这次是真的画错了。

## 我怎么错的

原稿 SVG 里苹果是一条 540 字符的 path，用**相对贝塞尔**（`c` 指令）。我手工把
相对坐标换算成绝对控制点写进 Swift，**错了 6 处，全部落在右侧缺口区域**（x≈18~21）：

| 段 | 我写的 | 正确值 |
|---|---|---|
| seg4 c1 | `(9.062, 23.934)` | `(10.062, 23.934)` |
| seg6 c1 | `(18.074, 23.440)` | `(18.074, 23.934)` |
| seg6 c2 | `(19.113, 21.564)` | `(19.113, 22.480)` |
| seg7 c2 | `(21.749, 17.683)` | `(21.749, 17.687)` |
| seg8 c1 | `(18.736, 17.584)` | `(21.736, 17.584)` ← **x 差 3** |
| seg8 c2 | `(18.593, 16.372)` | `(18.593, 16.376)` |
| seg9 c1 | `(18.529, 8.246)` | `(18.529, 9.700)` |
| seg9 c2 | `(20.729, 8.012)` | `(21.035, 8.246)` |

`seg8 c1` 那个 x 差 3（`18.736` vs `21.736`）直接把缺口上沿的曲线拉塌了，
就是用户看到的"缺口形状不对劲"。

## 原稿自身也有坑

原稿的 path 字符串有一处**缺空格的数字粘连**：

```
... 2.208 3.09 3.792 3.0391.52-.065 ...
                            ^^^^^ 本意是 "3.039" 和 "1.52"
```

贪婪正则会把 `3.0391.52` 解析成 `3.0391` 和 `.52`，**错得离谱**。正确值应是
`3.039` 和 `1.52`（也就是 `3.792 3.039` 之后接 `1.52 -.065`）。

## 解法：脚本化，不手抄

写了 `tools/svgpath2cg.py`，按 SVG 规范机械解析 path 并直接生成 CoreGraphics 调用序列：

```bash
python3 tools/svgpath2cg.py "M12.152 6.896c-.948 0-2.415..." > apple_gen.swift
```

它做了两件手工做不到的事：

1. **严格按 SVG 文法 tokenize**：命令字母与数字分离，数字支持隐式重复参数
   （一条 `c` 的参数用完后紧跟数字，视为继续下一条 `c`）。
2. **识别数字粘连**：扫描数字时遇到**第二个小数点**就断开，
   把 `3.0391.52` 正确切成 `3.039` 和 `1.52`，而不是贪婪吃成 `3.0391`。

验证闭合性：起点 `(15.530, 3.830)`、末点 `(15.529, 3.831)`，误差 0.001 属正常舍入。

## 顺带修的第二处：圆角矩形 vs squircle

差异图里除了缺口，边框还有一圈绿线。原因是我用 `CGPath(roundedRect:)` 画底板，
而原稿用的是 **macOS squircle 超椭圆 n=4.2**：

```python
A, CX, CY, N, STEPS = 496, 512, 512, 4.2, 96
px = CX + A * copysign(abs(cos t) ** (2/N), cos t)
py = CY + A * copysign(abs(sin t) ** (2/N), sin t)
```

改用同一公式后转角形状逐像素对齐。

## 修复效果（量化）

与原稿 1024 档对比（白色区域像素差）：

| 版本 | 我们缺少 | 我们多余 |
|---|---|---|
| 修复前 | **7446 px (0.71%)** | 607 px (0.06%) |
| 修复后 | **67 px (0.006%)** | 531 px (0.06%) |

不透明度：修复前 `90.9%` → 修复后 `87.6%`，与原稿 `87.6%` **完全一致**。
剩余 67/531 px 是超椭圆 96 段折线化与原稿渲染的舍入差，视觉不可辨。

# 教训总结

1. **矢量路径绝不能手抄。** 相对贝塞尔的绝对坐标换算有 6 个数字要算，错一个形状就变形。
2. **改完必须与原稿做像素级叠合验证。** 我上一轮只验证了"形状完整、左右对称"，
   这些指标都通过，但形状是错的。**"对不对"和"像不像"是两回事。**
3. **原稿不一定是对的。** 素材脚本自己就有数字粘连 bug，抄之前先确认它能不能正确解析。
4. 差异图要用**语义分区**（比白色区域），不能比整体 alpha —— 底板和苹果都不透明，
   按 alpha 比只会看到底板圆角差异，掩盖真正的形状问题。

# 待机时也显示「正在共享这台 Mac」——已修

服务启动后即使零客户端，macOS 菜单栏也常驻：

> **MacRDP** 正在共享这台 Mac 的桌面

这个提示**应用层关不掉** —— 它是系统屏幕录制隐私保护的强制提示，
只要进程真在抓屏就会出现。

## 根因：上游无条件抓屏

`server/shadow/Mac/mac_shadow.c` 的 `mac_shadow_subsystem_start()` 里：

```c
if (!mac_capture_start(mac->capture))   // 一启动就抓屏，不看有没有客户端
```

而 `mac_shadow_capture_restart()`（显示器睡眠唤醒后）也是无条件重启抓屏。
**"在抓屏"与"有会话"完全脱钩**，提示就一直挂着。

## 改法：抓屏按需启动

| 时机 | 行为 |
|---|---|
| 服务启动 | 不抓屏，打 `capture deferred until a client connects` |
| 首个客户端连上 | `mac_shadow_ensure_capture()` 启动；失败则连接失败（不给黑屏） |
| 最后客户端断开 | `mac_shadow_release_capture()` 停止并释放 |
| 流意外结束 | 同步 `captureRunning = FALSE` |
| 显示器唤醒 restart | 仅 `clients > 0` 才重启 |

**关键细节：不能用 `mac->capture != nullptr` 判断是否在抓屏。**
`subsystem_init()` 阶段就 `mac_capture_new()` 建了对象但没 `start`，
所以额外加了 `BOOL captureRunning` 标记。

补丁与完整源码在 `patches/`，说明见 `patches/README.md`。

## 验证

日志（注意用 `script -q` 捕获，直接重定向到文件会因块缓冲看不到）：

```
[mac_shadow_subsystem_start]: capture deferred until a client connects
```

零客户端时菜单栏那个紫色"正在共享"图标消失 —— 实测确认。

---

# 显示「谁连进来了」—— 从 lsof 取对端 IP

需求：卡片里要能看出是哪个 IP 连接进来。

## 不用 FreeRDP 日志的原因

第一反应是去 shadow 日志里抓对端地址，但翻遍 `shadow_client.c` / `Mac/mac_shadow.c`
都没有稳定的「Client from <addr>」行 —— 只有分辨率、capabilities 之类的信息。
拿日志正则硬猜，结果就是「有时有、有时没有」，不可靠。

## 现成的数据源其实早就在用了

`ServerController.establishedClientCount()` 原本用 `lsof` 数 ESTABLISHED 连接来确定会话数。
`lsof` 输出的 `->` 右半边本来就带着对端地址和端口，只是原代码把端口剥掉、只留了个数量就扔了。

所以这次改成 `establishedPeers()`，一次 lsof 同时拿到「有几个人」和「分别是谁」：

```
freerdp-s 99354 longjing 29u IPv6 ... TCP [::1]:3389->[::1]:53855 (ESTABLISHED)
                                        └──── 本端 ────┘└── 对端 ──┘
```

顺带省了一次进程 spawn —— 这个函数 3 秒跑一次，多开一次 lsof 就要多扫一遍内核 fd 表。

## 三个必须处理的细节

### 1. 双栈去重：1 个客户端 = 2 条连接

同一次连接在双栈 socket 下会同时出现 IPv4 和 IPv6 两条 ESTABLISHED。
按「对端地址」去重才是真实会话数，按连接数会翻倍。

### 2. `::ffff:` 前缀必须剥掉

macOS 双栈 socket 常把 IPv4 客户端报成 `::ffff:10.0.0.5`。
同一个客户端可能这次报 `10.0.0.5`、下次报 `::ffff:10.0.0.5`，不归一化会看着像两台机器。

只剥「点分十进制」那种映射；`::ffff:7f00:1` 这类十六进制压缩形态保持原样
（剥了反而看不懂，而且它极少出现）。

### 3. `Text("\(int)")` 会给端口加千分位

这是真的踩到了。端口写成 `Text(":\(peer.port)")`，界面显示 **`:53,604`** ——
SwiftUI 的 `Text` 对整数插值会走本地化数字格式化，端口加千分位毫无意义。

修法：先转 String 再拼。

```swift
Text(":" + String(peer.port))   // 正确
Text(":\(peer.port)")           // 显示 :53,604
```

## 窗口高度：固定 358 装不下

`T.compactH = 358` 是原来无会话时的高度。加进「连接来源」那一块后内容变高，
而窗口高度由 AppKit 固定，结果**底部的「开机启动」开关和「停止」按钮被挤出可视区** ——
截图里能直接看到按钮只剩一条边。

原来的高度逻辑只跟 `ui.showLog` 走（358 / 566 两档），漏了「会话出现」这一维。
改成按需叠加：

```swift
private var desiredHeight: CGFloat {
    var h = ui.showLog ? T.expandedH : T.compactH
    if ui.showLog == false, !ctl.stats.peers.isEmpty { h += T.peersH }  // 90
    return h
}
```

并在 `stats.peers.count` 和 `state` 变化时都重新上报高度
（AppKit 的原点是左下角，`resizeWindow` 里要同步挪 `origin.y` 才能保持顶边不动，
这段原逻辑已经有，不用改）。

实测：无会话 358 → 有会话 448 → 断开回收 358。

`main.swift` 创建窗口时的初始高度也要用同一套逻辑，
否则「App 重开时已有会话」这一档会以矮窗口启动。

## 来源网段标签

给每条来源加个 `本机 / 局域网 / 公网` 标签。不查 GeoIP、不联网，纯按地址前缀判断，
只要能区分三档就够用：

| 判据 | 结果 |
|---|---|
| `::1`、`127.` | 本机 |
| `10.`、`192.168.`、`172.16~31.`、`100.64~127.`（运营商级 NAT） | 局域网 |
| `169.254.`、`fe80:` | 局域网（链路本地） |
| `fc00::/7`（ULA） | 局域网 |
| 其余 | 公网 |

公网用橙色 `Capsule` 标出来 —— 这是唯一需要留意的（真有人从外网连进来了），
内网/本机用灰色，不抢视线。

## 顺带修掉的一个静默 bug

`writeBanner()` 在 `logHandle == nil` 时会走 `FileHandle(forWritingAtPath:)` 兜底写文件。
但这个方法**要求文件已存在**，不存在直接返回 nil，消息静默丢失 ——
所以 `init()` 阶段想写的日志永远看不到。

```swift
if !FileManager.default.fileExists(atPath: Cfg.logFile) {
    FileManager.default.createFile(atPath: Cfg.logFile, contents: nil)
}
```

另外 `start()` 会删掉旧日志文件重建，所以 init 里写的 banner 即使写成功也会被清掉。
开机自启状态的诊断日志因此改到 `start()` 之后由 App 调用 `logAutostartStatus()`。

## 验证

单测覆盖 15 组地址（v4/v6/ULA/链路本地/mapped/NAT），全通过：

```
✅ [2001:db8:d805:98::ffff] → 2001:db8:d805:98::ffff  公网
✅ 172.20.3.4              → 172.20.3.4               局域网
✅ 172.32.3.4              → 172.32.3.4               公网
✅ 100.100.1.1             → 100.100.1.1              局域网
✅ [::ffff:10.0.0.5]       → 10.0.0.5                 局域网
✅ [::1]                   → ::1                      本机
```

端到端实测两条路径：

| 场景 | 顶部状态 | 连接来源 | 窗口高度 |
|---|---|---|---|
| 无会话 | 正在共享这台 Mac | 不显示 | 358 |
| IPv4 回环连接 | 127.0.0.1 已连接 | 127.0.0.1 `本机` :53650 | 448 |
| IPv6 回环连接 | ::1 已连接 | ::1 `本机` :53855 | 448 |
| 断开后 | 正在共享这台 Mac | 不显示 | 358 |

日志同步记录（`~/Library/Logs/MacRDP.log`）：

```
[18:39:08] [INFO][macrdp] - [ui]: 客户端已连接：127.0.0.1（当前 1 个会话）
[18:40:01] [INFO][macrdp] - [ui]: 客户端已断开，等待新连接
```

## 一个排查过程中的假警报

`sfltool dumpbtm` 里登录项 URL 显示成 `/Users/501/...`，而实际 App 在 `/Users/longjing/...`，
一度以为自启记录是陈旧的。其实 **501 就是 longjing 的 uid**，`sfltool` 用 uid 拼了显示路径，
是已知显示怪癖，不是真路径。判断自启状态要以 App 内 `SMAppService.mainApp.status` 为准。

另外截 `Switch` 控件时缩略图容易看错成灰色关闭 —— 开关实际是蓝色的。放大裁切再确认。

---

# 打包分发给其他 Mac

需求：打包成别的 Mac 能直接用的安装包。

## 先说格式：不是 .ipa

`.ipa` 是 iOS/iPadOS 的包格式，Mac 上双击根本装不了。Mac 的分发形式是：

| 格式 | 用途 |
|---|---|
| `.dmg` | 最常见，拖进「应用程序」即可。本项目采用 |
| `.zip` | 内放 `.app`，解压后拖过去 |
| `.pkg` | 安装器，能执行脚本（本项目不需要） |

## 三个必须先解决的障碍

### 障碍 1：FreeRDP 不在包里

App 本体只有 1.6M，真正干活的 `freerdp-shadow-cli` 装在开发机的
`~/Applications/freerdp`。直接拷 `.app` 过去会报「找不到 shadow 服务端」。

而且依赖不止 FreeRDP 自己的 6 个库 —— 还有 **4 个 Homebrew 库**：

```
libfreerdp3.3.dylib            → /opt/homebrew/opt/openssl@3/lib/libssl.3.dylib
libwinpr3.3.dylib              → /opt/homebrew/opt/uriparser/lib/liburiparser.1.dylib
                               → /opt/homebrew/opt/jansson/lib/libjansson.4.dylib
```

对方没装 brew 就起不来。**10 个库全部得内嵌。**

### 障碍 2：sam/SAM 是密码哈希

```
longjing:<NTLM HASH>::<FHASH>::<...>:
```

这是登录密码的 NTLM 哈希，**绝不能随包外发**。打包脚本刻意不拷它。

### 障碍 3：开机自启按 bundle 路径注册

`SMAppService` 用 bundle id + 路径注册，两台机器共用同一 id 会互相干扰。
分发包不预设开机自启，由对方自己开。

## 认证方式的真相：帮助文本是反的

原本担心「不打包 SAM 就没法认证」，查源码发现帮助文本写反了：

`freerdp-shadow-cli /help` 说：
> If authentication against PAM is desired, start with -sec-nla

但 `shadow_client.c:640` 的实际逻辑：

```c
if (server->authentication && !(NlaSecurity || ExtSecurity))
{
    if (subsystem->Authenticate)
        authStatus = subsystem->Authenticate(...);   // ← PAM 在这里
}
```

**`!(NlaSecurity || ExtSecurity)`** —— 开了 NLA 反而**不进** PAM 分支。
所以正确对应是：

| 参数 | 认证来源 | 需要 SAM？ |
|---|---|---|
| `/sec:nla` + `/sam-file` | NTLM 校验 SAM 里的哈希 | 是 |
| `/sec:tls` | **PAM（macOS checkpw）** | 否 |

`-sec-nla` 里的 `-` 是**关闭**该选项，`/sec:` 是指定协议族，两回事。

PAM 已编译进 `libfreerdp-shadow-subsystem`（能找到 `checkpw` / `pam_start` 字符串），
所以只要 `/sec:tls` 就能用**目标机自己的登录密码**认证，凭据泄露风险归零。

实测两条拒绝路径都正确：

```
login as 'longjing' failed: authentication error                    ← 密码错
login as 'fakeuser' refused: this screen belongs to 'longjing'      ← 用户不对
```

代码据此做成自适应：**有 SAM 用 NLA（本机开发环境不变），没 SAM 自动切 PAM**。

## rpath 重写：三个坑

### 坑 1：dylib 只看依赖，漏了 ID

`otool -L` 看的是「我依赖谁」。但库文件里还有个 `LC_ID_DYLIB`（「我是谁」），
Homebrew 的库把它写成了自己的绝对路径。不改的话包内永远能查到
`/opt/homebrew/...`，校验永远过不了 —— 而且**无法区分是真依赖还是纯 ID**，
是个会掩盖问题的坑。

```bash
install_name_tool -id "@rpath/$(basename "$f")" "$f"
```

校验时要**两个都查**：

```bash
otool -L "$f" | tail -n +2 | awk '{print $1}'   # 依赖
otool -D "$f" | tail -n +2                       # ID
```

### 坑 2：libssl 依赖的是 Cellar 带版本号的路径

```
/opt/homebrew/Cellar/openssl@3/3.5.10/lib/libcrypto.3.dylib
```

不是 `opt` 符号链接。硬编码 `opt` 前缀会漏掉它。
用「取 basename + 查包内有没有同名库」才通用。

### 坑 3：文件名要用 @rpath 里记录的名字

otool 记录的是 `@rpath/libfreerdp3.3.dylib`（不带 3.34.2），
落盘就必须叫这个名字。用真实文件名会找不到。

另外 `cp -L` 必须跟符号链接：`~/Applications/freerdp/lib/` 下
`libfreerdp3.3.dylib` 是指向 `libfreerdp3.3.34.2.dylib` 的符号链接。

## 签名顺序

`install_name_tool` 改过 Mach-O 后原签名失效。顺序必须是：

1. 改完所有 rpath / id
2. 删掉残留的 `_CodeSignature` 目录
3. **由内向外**签：先 `lib/*.dylib`，再 `bin/freerdp-shadow-cli`，最后整个 `.app`

## 验证：不能只看「能启动」

自包含最容易犯的错是「在我机器上能跑」—— 因为本机本来就有 brew 和 FreeRDP，
`@rpath` 失效也会 fallback 到绝对路径，看着一切正常。

必须验证**实际加载了哪些库**：

```bash
env -u DYLD_LIBRARY_PATH DYLD_PRINT_LIBRARIES=1 \
  ./MacRDP.app/Contents/Resources/freerdp/bin/freerdp-shadow-cli /version
```

期望：所有 `libfreerdp*` / `libwinpr*` / `libssl` / `libcrypto` /
`libjansson` / `liburiparser` 都来自 **App 包内**，其余全是 `/usr/lib` 或 `/System`。
**一个 `/opt/homebrew` 都不能有。**

实测结果（通过）：10 个库全部从包内加载，零 homebrew 路径。

再做端到端：把 `.app` 拷到 `/tmp/target-sim/`（那里**没有** `sam/SAM`），
启动后日志应显示 `认证方式：PAM`，且正确密码能连上、错误密码被拒。

## 用法

```bash
./package-dmg.sh
# 产物: dist/MacRDP-<version>-arm64.dmg
```

脚本会依次：构建 → 内嵌 10 个库 → 重写 rpath/id → 重签 → 六项校验 → 生成 DMG。
校验不过会明确报出来，不会静默产出一个坏包。

## 分发包现状

| 项 | 值 |
|---|---|
| 产物 | `dist/MacRDP-2.1-arm64.dmg`，5.7M |
| App 包 | 12M（lib 10M + bin 68K + 本体 1.6M） |
| 架构 | arm64（Apple Silicon） |
| 最低系统 | macOS 26.0 |
| 认证 | PAM（目标机自己的登录密码） |
| 含凭据 | 否 |
| 签名 | Apple Development（对方需在隐私与安全性里「仍要打开」） |

**局限**：只支持 Apple Silicon。Intel Mac 需要重新编译 x86_64 版 FreeRDP
（`-DCMAKE_OSX_ARCHITECTURES=x86_64`），本脚本未覆盖。

---

# Gatekeeper 拦截：「Apple 无法验证 MacRDP.app」

现象：把 DMG 拷到另一台 Mac，双击 App 弹出

> **未打开 "MacRDP.app"**
> Apple 无法验证 "MacRDP.app" 是否包含可能危害 Mac 安全或泄漏隐私的恶意软件。
> ［完成］ ［移到废纸篓］

## 定性：不是 App 坏了，是通行证不够格

```
$ spctl -a -t exec MacRDP.app
MacRDP.app: rejected
origin=Apple Development: 342302695@qq.com (T354K5Z5G2)
```

macOS 从 Big Sur 起，Gatekeeper 只认两种凭证：

| 凭证 | 获取条件 | 本项目 |
|---|---|---|
| **Developer ID** 签名 | $99/年 Apple Developer Program | ❌ 没有 |
| **公证（Notarization）** | 同上（需 Developer ID） | ❌ 没有 |

现在用的是 **Apple Development** 证书 —— 它的设计用途是「在自己开发机上调试」，
不是对外分发。macOS 一看是它，直接判 `rejected`。

**换签名方式也没用。** 实测对照：

| 签名 | spctl 评估 |
|---|---|
| Apple Development | rejected |
| adhoc（`codesign -s -`） | rejected |

没有 Developer ID，怎么签都是 rejected。

## 找出真正的触发条件：quarantine

```bash
$ xattr -l MacRDP-2.1-arm64.dmg
com.apple.quarantine: 0082;6b1a9025;WeChat;
```

最后那个 `WeChat` 就是线索 —— **文件是从微信传过来的**。任何经微信 / QQ /
浏览器 / 邮件 / AirDrop 落地的文件，系统都会自动打上 `com.apple.quarantine`，
这才是 Gatekeeper 出面的触发点。

实测三步对照，结论很干净：

| 操作 | 结果 |
|---|---|
| 带 quarantine + 双击 | ❌ 完全不启动 |
| 去掉 quarantine + 双击 | ✅ 正常启动（进程确实起来了） |

（在开发机上直接构建的 App 没有 quarantine，所以从来不弹这个框 ——
这是「我这儿好好的」的典型来源。）

## 解法一：Control + 点击（推荐，零成本）

> **按住 Control 键点 App 图标 → 选「打开」→ 弹窗里再点「打开」**

走一次之后系统会记住，以后双击就行。

⚠️ 坑：新版 macOS 对微信来源的文件可能连这个后门都不给
（弹窗里只有「完成」和「移到废纸篓」，没有「打开」）。那就用解法二。

## 解法二：隐私与安全性面板

1. 先双击一次（会被拦，就是为了让系统在面板里留一条记录）
2. 系统设置 → 隐私与安全性 → 往下滚
3. 看到「已阻止使用 MacRDP」→ 点「仍要打开」

## 解法三：命令行拆标记

```bash
xattr -dr com.apple.quarantine /Applications/MacRDP.app
```

一次搞定，之后永久可用。适合自己另一台机器。

## 唯一「干净」的解法

买 Developer ID（$99/年）→ 用 `notarytool` 公证 → `stapler` 钉票。
之后对方双击即开，零提示。个人自用不值当，但**如果哪天要给不特定人群分发，
这是唯一的正路**，别在绕过上花时间。

## 顺带修掉一个被掩盖的路径 bug

验证 Gatekeeper 时把 App 拷到 `/tmp` 跑，发现服务起不来 ——
顺藤摸瓜挖出一个一直潜伏的问题。

原来的「项目根」是这样算的：

```swift
// .../MacRDP.app/Contents/MacOS/MacRDP -> 上溯 5 层 = 项目根
var url = exe
for _ in 0..<5 { url = url?.deletingLastPathComponent() }
```

它假定布局是 `<root>/app/MacRDP.app/Contents/MacOS/MacRDP`。
开发机上刚好成立，所以从没出事。但装到 `/Applications/MacRDP.app` 后：

```
/Applications/MacRDP.app/Contents/MacOS/MacRDP
  ↑ 上溯 5 层 = "/"（磁盘根！）
```

于是去 `/sam/SAM` 找凭据 —— 永远找不到，**反倒"恰好"退化成了 PAM**
（因为找不到 SAM 就走 PAM 是设计行为），所以表面上还能用，
但这个"正确"纯属巧合，而且日志里会显示一个荒诞的路径，误导排查。

改法：从 bundle 往回走两层，并**校验结果里确实有 `app/MacRDP.app`**，
不像开发布局就返回 `nil`：

```swift
static var projectRoot: String? {
    guard let bundle = Bundle.main.bundleURL.resolvingSymlinksInPath() as URL? else { return nil }
    let candidate = bundle
        .deletingLastPathComponent()   // <root>/app
        .deletingLastPathComponent()   // <root>
        .path
    let marker = candidate + "/app/MacRDP.app"
    return FileManager.default.fileExists(atPath: marker) ? candidate : nil
}
```

`nil` 时 SAM 位置兜底到 **`~/Library/Application Support/MacRDP/sam/SAM`** ——
分发版用户仍可自己放一份 SAM 用 NLA，且不受 App 位置变化影响。

## 验证：真的装到 /Applications 才算数

光在项目目录里测是不够的（那里有 sam/SAM，路径判定也"恰好"对）。
必须 `cp -R` 到 `/Applications`，然后看日志：

```
[ui]: FreeRDP：App 内置（/Applications/MacRDP.app/Contents/Resources/freerdp）
[ui]: 认证方式：PAM（校验本机登录用户名与密码）
[ui]: 未找到 sam/SAM（位置 .../Application Support/MacRDP/sam/SAM），已自动改用 PAM
```

再实测连接：正确密码 → `客户端已连接：127.0.0.1`；错误密码 →
`ERRINFO_SERVER_INSUFFICIENT_PRIVILEGES`。两条都得对。

## 另外：spctl -vvv 会卡住打包脚本

打包脚本第一版在校验阶段用 `spctl -a -vvv -t exec` 抓输出，
结果整个流程挂在那里很久 —— 带 `-vvv` 时它会尝试联网查苹果的公证记录。
改成不带 `-vvv`、只取退出码就行（反正结果一定是 rejected）。
