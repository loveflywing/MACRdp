# MacRDP

**把 Mac 变成真正的 RDP 服务器，让 Windows 用系统自带的「远程桌面连接」直接连进来。**

不用装客户端（Windows 那边开箱即用），不用注册账号，不用经过任何第三方服务器中转。
Windows 连你 Mac 的方式，和连另一台 Windows 电脑完全一样。

```
┌─────────────┐        标准 RDP 协议          ┌──────────────────┐
│  Windows    │  ───────────────────────────► │  Mac             │
│  mstsc.exe  │        TCP 3389               │  FreeRDP shadow  │
│  （系统自带）│  ◄─────────────────────────── │  + 本机账户认证   │
└─────────────┘         4K 60fps              └──────────────────┘
             不需注册 / 不装客户端 / 不经第三方
```

---

## 它解决什么问题

| 方案 | 问题 |
|------|------|
| **ToDesk / 向日葵 / UU远程** | 两边都要装客户端；注册账号；画面经厂商服务器中转；免费版限速限画质 |
| **macOS 自带屏幕共享（VNC）** | 协议老，效率低；4K 下画面糊、拖影严重；Windows 端还得装 VNC 客户端 |
| **Parsec / Moonlight** | 为游戏串流设计，不是远程办公；多显示器、剪贴板、分辨率自适应都不行 |
| **MacRDP** | Windows 系统自带客户端直连，4K60，H.264 硬件编码，剪贴板互通，无第三方 |

底层是 [FreeRDP](https://github.com/FreeRDP/FreeRDP) 的 shadow server 加上一个原生 macOS 界面，
外加一处我们自己打的补丁（见[「抓屏按需启动」](#抓屏按需启动)）。

---

## 环境要求

| 项目 | 要求 |
|------|------|
| **Mac（服务端）** | Apple Silicon，macOS 26.0+（在 macOS 27 上开发验证） |
| **Windows（客户端）** | Windows 10 / 11，自带 `mstsc` 即可 |
| **网络** | 两端能互访即可。公网直连通常需要 IPv6（见[网络怎么通](#网络怎么通)） |

> Intel Mac 理论上可用，但本项目只在 Apple Silicon 上编译验证过（`-target arm64-apple-macosx26.0`）。

---

## 两种安装方式

### 方式 A：直接装打包好的 App（推荐给只想用的）

从 [**Releases**](https://github.com/loveflywing/MACRdp/releases) 下载 `MacRDP-2.5-arm64.dmg`（5.7 MB），
拖进「应用程序」，然后：

```bash
# 首次打开会提示「Apple 无法验证」，这是正常的（没买苹果开发者证书）
# 去「系统设置 → 隐私与安全性」，滚到底部点「仍要打开」
xattr -dr com.apple.quarantine /Applications/MacRDP.app   # 或者用这条命令
open /Applications/MacRDP.app
```

App 是**完全自包含**的：FreeRDP 二进制和全部 10 个依赖库都塞在包内，
不需要 `brew install` 任何东西。已验证零外部依赖（`DYLD_PRINT_LIBRARIES` 检查无 `/opt/homebrew`）。

首次启动会要求**屏幕录制权限**（系统设置 → 隐私与安全性 → 屏幕录制），必须给，
否则抓不到画面。给完权限需要重启一次 App。

### 方式 B：从源码构建

```bash
git clone https://github.com/loveflywing/MACRdp.git && cd MACRdp

# 1. 装依赖
brew install cmake ninja openssl@3 uriparser jansson pkg-config

# 2. 编译 FreeRDP（带 server + shadow + VideoToolbox 硬编）
git clone -b 3.34.2 --depth 1 https://github.com/FreeRDP/FreeRDP.git /tmp/freerdp-src
cd /tmp/freerdp-src

# 2.1 打上「抓屏按需启动」补丁（可选，但强烈建议，见下方说明）
patch -p0 < /path/to/mac-rdp/patches/0001-mac-shadow-full.patch

cmake -B build -G Ninja \
  -DCMAKE_INSTALL_PREFIX="$HOME/Applications/freerdp" \
  -DWITH_SERVER=ON -DWITH_SHADOW=ON \
  -DWITH_APPLE_VIDEOTOOLBOX=ON -DWITH_GFX_H264=ON \
  -DWITH_PAM=ON -DWITH_MANPAGES=OFF
cmake --build build -j8
cmake --install build

# 3. 回到项目目录构建 App
cd /path/to/mac-rdp
./build-app.sh
open app/MacRDP.app
```

`build-app.sh` 会自动找 `Apple Development` 证书签名；找不到就退化成 adhoc 签名
（能跑，但每次重编译 TCC 权限都要重新授权一遍）。

想打包成可分发的 DMG：`./package-dmg.sh`，产物在 `dist/`。

---

## 怎么用

### Mac 这边

1. 打开 MacRDP.app，点「启动」
2. 界面上会显示形如 `[2001:db8::1]:3389` 或 `192.168.1.20:3389` 的连接地址
3. 点地址框直接复制

界面下方会实时显示**谁连进来了**：对端 IP、端口、是公网还是局域网。
多个客户端同时连也行，会话数会自动统计。

### Windows 这边

按 `Win + R`，输入 `mstsc`，回车：

- **计算机**：粘贴上一步复制的地址（IPv6 要带方括号，复制出来就是对的）
- **用户名 / 密码**：这台 **Mac 的登录用户名和密码**

也可以在 mstsc 里「显示选项 → 本地资源 → 剪贴板」勾上，实现两边复制粘贴互通。
仓库里的 `win/MacRDP.rdp` 是一份调好参数的配置，改掉地址和用户名就能双击用。

> **关于密码**：MacRDP 校验的是你 Mac 的开机登录密码。
> 走的是 PAM 直通（macOS 的 `checkpw`），没有任何凭据文件落盘，
> 密码只在一次校验中使用。

### 报「没有授权此用户进行远程登录」怎么办

Windows 弹这个提示时，**它几乎从来不是真的账号权限问题**。
这句话是 RDP 协议里 `ERRINFO_SERVER_INSUFFICIENT_PRIVILEGES` 的中文翻译，
而本项目只有一处会发它 —— 服务器端认证没通过。

#### 最常见的原因：认证方式退化成了 PAM

**这是「之前能连、现在突然连不上」的头号原因。**

服务端的认证方式由「有没有 SAM 文件」决定，两种行为差别很大：

| | 有 SAM（NLA） | 没 SAM（PAM） |
|---|---|---|
| 启动参数 | `/sec:nla /sam-file:...` | `/sec:tls` |
| mstsc 行为 | **主动弹凭据框** | 拿当前 Windows 账户**静默登录** |
| 密码是否送达 | ✅ 送到了 | ❌ 经常是空的 |
| 结果 | 能连 | 报「没有授权此用户」 |

**为什么 PAM 下密码会是空的**：`/sec:tls` 只启用 TLS、不开 NLA。
这种组合下 mstsc 认为该走 NLA 认证，而服务端没开，于是它不弹框、
直接拿当前 Windows 登录账户去试，密码字段留空。

一条命令确认当前是哪种：

```bash
grep "认证方式" ~/Library/Logs/MacRDP.log | tail -1
```

看到 `PAM` 就是它。**修复：生成 SAM 文件，切回 NLA。**

App 内置了 `winpr-hash`，在终端跑（把 `你的密码` 换成 Mac 登录密码）：

```bash
mkdir -p ~/Library/Application\ Support/MacRDP/sam
/Applications/MacRDP.app/Contents/Resources/freerdp/bin/winpr-hash \
  -u "$(whoami)" -p '你的密码' -f sam -v 1 \
  > ~/Library/Application\ Support/MacRDP/sam/SAM
chmod 600 ~/Library/Application\ Support/MacRDP/sam/SAM
```

然后**重启服务**（App 里点停止再启动），日志里应变成：

```
认证方式：NLA（校验 sam/SAM 中的凭据）
```

> ⚠️ **SAM 文件里是密码的 NTLM 哈希，等同于明文密码。**
> 权限必须 600，绝不能提交到仓库（`.gitignore` 已排除）。
> 想彻底不落凭据，就用 PAM 模式，但要接受 mstsc 可能不弹框这个行为。

#### 其他可能：用户名不对

```
✓ longjing
✗ Longjing                              （大小写敏感）
✗ longjing@mac                          （带了主机名）
✗ longjing.local                        （带了域名）
✗ administrator                          （Windows 习惯填法）
✗ 你的邮箱                               （Apple ID 不是登录名）
```

在 Mac 终端跑 `whoami`，输出的那个就是。

#### 看日志一眼定位

```bash
grep "auth debug\|login refused" ~/Library/Logs/MacRDP.log | tail -3
```

新版会打出完整的协商状态：

```
[auth debug] user=longjing password=(EMPTY) security: RDP=0 TLS=1 NLA=0
```

重点看两个字段：

| 字段 | 说明 |
|---|---|
| `password=(EMPTY)` | 密码没送到 → 就是上面说的 NLA/PAM 问题 |
| `NLA=0` | 服务端没开 NLA → mstsc 不会弹凭据框 |

正常应该看到 `password=(set)` 和 `NLA=1`。

---

## 网络怎么通

这部分是很多人卡住的地方，说清楚。

### 同一个局域网

最简单：Mac 和 Windows 连同一个路由器，Windows 直接填 Mac 的局域网 IP（`192.168.x.x`）就行。

### 跨公网

**推荐 IPv6 直连。** 原因：

- 中国教育网（CERNET）和多数家宽已经下发公网 IPv6
- IPv6 **没有 NAT**，不用做端口映射，Mac 拿到地址就能被连
- IPv4 公网直连基本走不通：家宽没公网 IP，校园网入站被防火墙拦

验证方法：

```powershell
# Windows 上测
ping -6 <你的IPv6地址>
Test-NetConnection -ComputerName <你的IPv6地址> -Port 3389
```

如果 Windows 没有 IPv6，就得用 IPv4 方案，那就需要：

- 路由器上给 Mac 做**端口转发**（3389 → Mac 的局域网 IP）
- 或者用 Tailscale / ZeroTier 组虚拟局域网（也是零配置，但需要装客户端，失去「开箱即用」优势）

### 防火墙

macOS 的应用程序防火墙默认可能拦入站连接。如果连不上：

```bash
sudo /usr/libexec/ApplicationFirewall/socketfilterfw --add \
  /Applications/MacRDP.app/Contents/Resources/freerdp/bin/freerdp-shadow-cli
sudo /usr/libexec/ApplicationFirewall/socketfilterfw --unblockapp \
  /Applications/MacRDP.app/Contents/Resources/freerdp/bin/freerdp-shadow-cli
```

---

## 抓屏按需启动

这是本项目打的补丁之一，值得单独说。

FreeRDP 原版的 macOS shadow server 一启动就立刻开始抓屏。
macOS 对此的反应是在菜单栏弹一个常驻提示：

> **正在共享这台 Mac**（屏幕录制图标）

问题是：**这个提示一弹出来就不会消失，哪怕根本没有客户端在连。**
你只是让服务待命，系统却一直在告诉你「有人在看你的屏幕」。

`patches/0001-mac-shadow-full.patch` 改的就是这个：
把 `mac_capture_start()` 从「服务启动时」推迟到「第一个客户端连上时」，
断开后自动释放。效果：

- 待命时 → 菜单栏干净，无任何提示
- 有人连进来 → 提示出现（这时候本来就该出现）
- 断开 → 提示消失，抓屏资源释放

副作用：客户端连上后要等几十毫秒才出第一帧。实测感知不到。

---

## 锁屏 / 熄屏也能连进来

**这是本项目最关键的补丁，解决了一个看起来「不可能」的问题。**

默认情况下（原版 FreeRDP），Mac 一旦锁屏或显示器熄灭，远程就连不进来了。
这不是权限问题，而是**四个**连锁的 bug 叠在一起。
（前两个让服务根本起不来，后两个让它起来了也抓不到画面。）

### 死因一：枚举显示器时排除了睡眠中的屏

```c
// 上游代码
CGGetActiveDisplayList(...)   // 只返回「正在活动」的显示器
```

显示器一睡，活动列表就空了 → `count == 0` → `no display found` →
**整个 shadow server 起不来**。

如果服务是「登录时自动启动」的，而启动那一刻屏幕恰好睡着，服务就从开机起就没起来。

**修法**：改用 `CGGetOnlineDisplayList()`，它返回所有**在线**显示器（含睡眠中的）。
服务能正常初始化，屏幕保持熄灭。

### 死因二：init 阶段强制创建抓屏对象

```c
// 上游代码
mac->capture = mac_capture_new(&mac->config);
if (!mac->capture) return -1;      // ← 直接让整个服务退出
```

`mac_capture_new()` 要问 ScreenCaptureKit 拿「可抓取的显示器」列表，
**睡眠的屏幕不在那个列表里**，于是创建失败，服务又起不来。

**修法**：降级为警告。我们的「按需抓屏」本来就不需要 init 阶段有对象，
等客户端连上时再创建。

### 死因三：唤醒显示器的代码在检查之后

```c
// 上游代码顺序
1. mac_shadow_ensure_capture()        // 先检查显示器（睡着就 return FALSE）
2. IOPMAssertionDeclareUserActivity() // 才想着叫醒它（永远走不到）
```

**先检查门开没开，开不了就放弃；钥匙明明在手里，但没掏出来。**

**修法**：加 `mac_shadow_wake_display()`，把顺序倒过来 ——
先 `IOPMAssertionDeclareUserActivity()` 唤醒，轮询等显示器真的亮起来（最多 3 秒），
然后再启动抓屏。

### 死因四：一个每秒都在拆掉抓屏的定时器（最隐蔽）

这条是前三条都修好之后**依然连不上**的原因。

```c
// 上游 mac_shadow_check_displays()，每 1 秒跑一次
CGGetActiveDisplayList(0, nullptr, &count);     // 数「活动」显示器
if ((count == mac->common.numMonitors) && ...)  // numMonitors 来自「在线」列表
    return;
mac_shadow_displays_changed();                  // 判定「显示器变了」，拆掉重建
```

**单位对不上**：屏幕一睡，Active 是 0，而 `numMonitors` 还是 1，条件永远不成立。
于是**每秒执行一次 `mac_capture_free()` + 重建**。

后果非常刁钻：客户端连上时 `ensure_capture()` 刚建好抓屏对象，
1 秒内就被这个定时器拆掉了，`startCapture` 撞上已释放的图形上下文，
报 `1003 (kCGErrorInvalidContext)`。日志看起来像是"抓屏本身坏了"，
真正的原因却是一个完全无关的显示器轮询。

**修法**：改用同一来源（Online）比较数量，并且**显示器睡着时根本不查**。

### 附带发现：显示器 ID 在唤醒瞬间会漂移

实测显示器从睡眠被叫醒时，`CGDirectDisplayID` 会短暂变成另一个值：

```
10:35:04:605  displays changed: sharing display 26   ← 变成 26
10:35:05:880  displays changed: sharing display 2    ← 又变回 2
```

按 ID 比较就会把同一次唤醒误判成"换了显示器"，再触发一次拆建。
稳定的身份是 `CGDisplayVendorNumber` / `CGDisplayModelNumber`（面板的物理标识），
用它判断"还是不是同一块屏"。

### 还有一处：抓屏启动没有重试

`mac_capture_new()` 成功 ≠ `mac_capture_start()` 成功。显示器刚醒的那一两秒，
`startCapture` 会返回 `1003`，因为底层图形上下文还在重建。
上游一次失败就放弃，客户端直接被踢。

**修法**：new + start 一起重试，最多 20 次 × 300ms。
重试期间的失败降为 DEBUG 日志（否则正常的重试在日志里看着像崩溃）。

### 实测验证

```
连接前: Active: 0  Asleep: 1   ← 屏幕完全睡眠，服务已在监听
连接后: Active: 1  Asleep: 0   ← 屏幕被自动唤醒
客户端: 持续 12 秒不被踢出（timeout 主动结束）
日志:   displays changed 触发 0 次，无致命 ERROR
```

**屏幕熄灭、锁屏状态下，客户端能连进来，并且屏幕会被点亮。**

> **说明**：抓到的是锁屏界面（时钟、头像、密码框），不是你的桌面。
> 想进桌面仍然要输入密码 —— 这是 macOS 的安全设计，不能也不该绕过。
> 唤醒显示器后 Mac 自己的屏也会亮，因为抓屏必须有像素可抓。

### 死因五：唤醒判据恒为真，重试期间也不唤醒（v2.2 修）

上面四条修好后，「熄屏能连上」了，但**真正连进来仍然失败**：
输完密码 → 黑屏一会 → 鼠标指针不变色 → 断开。日志连发 20 次
`the display is not ready for capture yet`，全程没有一条 wake 记录。

两个新发现，都是「判据写错了」：

**（1）`CGDisplayIsActive()` 对不存在的 display ID 也返回 `true`**

本机实测（macOS 27 / Mac mini M6）：

| display ID | `IsActive` | `IsAsleep` | `PixelsWide` | `Bounds` |
|---|---|---|---|---|
| `2`（真实主屏） | true | false | 1920 | `{0,0,1920,1080}` |
| `9999`（**不存在**） | **true** | true | 0 | `{0,0,0,0}` |
| `26`（入睡瞬间的过渡 ID） | **true** | true | 0 | `{0,0,0,0}` |

它回答的是「这个 ID 在 CG 记录里算不算 active 条目」，**不是**「这块屏亮着」。
拿它当判据等于把 `wake_display()` 写成进门就 `return TRUE` —— 唤醒分支永远进不去。

**修法**：判据换成「有没有像素」——`CGDisplayPixelsWide/High != 0` 且 `Bounds` 非空。

**（2）重试循环只干等，从不叫醒屏幕**

屏幕真睡时 `SCShareableContent` 返回 **0 块屏**（`pmset displaysleepnow` 后
连续采样 20 次，每次间隔 350ms，恒为 0；而 `pixels` 仍报 1920x1080，
只有幽灵 ID 才退化成 0）。`mac_capture_new()` 内部依赖这个列表，
所以必然返回 NULL，**等多久都不会自己出现**。

**修法**：重试循环里每 4 次（约 1.2 秒）补一次
`IOPMAssertionDeclareUserActivity`，持续把屏真正点亮。

实测 `IOPMAssertionDeclareUserActivity` 的效果：

| 时间 | `asleep` | `SCcount` |
|---|---|---|
| 唤醒前 | 1 | **0** |
| t=0.4s | 1 | **1** ← SC 先就绪 |
| t=1.3s | 0 | 1 |

注意 **SC 比 `asleep` 标志先就绪**（0.4s vs 1.3s）—— 判据必须看 SC / 像素，
不能等 `asleep` 归零，否则白等 1 秒。

**对照实验**（同机、同样先 `displaysleepnow`，只改「重试期间是否唤醒」）：

| 重试期间 | 结果 |
|---|---|
| 只干等（v2.1） | ❌ 20 次全失败 —— 与用户日志完全一致 |
| 每 4 次唤醒（v2.2） | ✅ **第 5 次、2.3 秒**成功 `startCapture` |

**（3）抓屏失败不再踢掉客户端**

原来 `client_connect()` 里：

```c
if (firstClient && !mac_shadow_ensure_capture(mac))
    return FALSE;        // ← 这就是「黑屏一会然后退出」的直接原因
```

抓屏起不来只影响**第一帧何时到达**，不影响连接本身。现在失败也放行，
并 `SetEvent(lostEvent)` 让子系统线程每秒重试；客户端先停在黑窗口里，
但连接是活的，屏一亮画面就补上。

真实熄屏 + 客户端连入的实测日志（v2.2）：

```
wake_display: the display is off (id 2 has no pixels): asking the system to wake it
ensure_capture: capture started: a client is connected        ← 0.9 秒后
```

---

## 鼠标跟手彻底解决：突发合并 + 静默期（v2.5）

v2.4 修好了「指针落点偏了」，但用户实测反馈**指针仍然回弹**：

> 「按比例缩水，慢速也缩。比方说我往右移动了 5，指针右移到 4 之后又闪回了 3」

v2.5 系列把这个问题查到底了。整轮排查靠的是**可开关的取证日志**，
而不是猜 —— 前后共分析了 15 万行真实事件记录。

### 三个独立的 bug，逐个定位

#### 一、客户端把鼠标事件攒成突发串（`v2.5-throttle`）

实测 36,245 个移动事件：

| 指标 | 数值 |
|---|---|
| 同毫秒内到达（间隔 0ms）的事件 | **93.3%** |
| 挤在突发串里的事件 | 95%（共 576 串，最长 **295 个**）|
| 最快一串 | 291 个事件 / **5ms** 内走完，位移 374 点 |

原来每个事件都立刻 `CGEventPost`。`CGEventPost` 是**异步**的，一次突发就把
系统事件队列灌满（实测 800 个零间隔事件要 ~200ms 才排空），光标追不上，
中途还出现倒退 —— 实测 21,025 行日志里光标倒退 **28 次，中位 52 点、最大 614 点**。

**修法**：纯移动只在队列里留最新点，按 `MAC_SHADOW_MOUSE_MS` 节流投递；
拖动（有按钮按下）不合并，因为画图/选字依赖轨迹。实测 8000 个事件合并成
2000 次投递（4:1），速率 62.5 次/秒，远低于积压阈值。

#### 二、回传位置用错了点（`v2.5b-echo`）

光标位置回传必须报告「客户端最后一次**要求**的点」（`pointerPending`），
不能报告「最后一次**投出去**的点」（`pointerPosted`）。

节流之后这两者会不一样：最新点可能还躺在队列里没投出去。此时用
`pointerPosted` 回传，发出去的是**落后好几个点的旧位置** —— 客户端刚画到 4，
服务端报 3，它就闪回 3。这完美解释了「慢速正常、快速回弹」：慢速下每个点
都立即投，两者相同；快速下全被合并，差距最大。

**修法**：`pendingValid` 时用 `pending`，否则才用 `posted`。
实测 95 次回传与客户端坐标**偏差全部为 0**。

#### 三、静默期被无符号回绕击穿（`v2.5d-wrapfix`）—— 最难找的一个

原代码：

```c
if (now - input < MAC_SHADOW_CURSOR_QUIET_MS) return;   // 静默期内不回传
```

`now` 是主循环开头取的，`pointerInput` 是**网络线程**随时写的。本轮要跑完
`check_displays` / `flush` / `cursor_update` 才走到这里，**完全可能出现
`input > now`**。此时 `now - input` 是无符号减法，回绕成 1.8×10¹⁹ 这样的
巨大数，`< 500` 恒为假 → **静默期当场失效** → 立刻发出回传，而那个回传
带着「客户端刚开始移动时」的旧位置。

实测证据：483 次回传里 **453 次都在 500ms 静默期内**（中位 1ms，210 次是
0ms）—— 静默期从来没生效过。这个 bug 偶发、取决于线程时序，症状看起来
像「时序抖动」而不像算术错误，所以藏了三个版本。

**修法**：改成 signed 差值，一次盖住两种情况。

```c
const INT64 idle = (INT64)now - (INT64)input;
if (idle < (INT64)MAC_SHADOW_CURSOR_QUIET_MS) return;
```

`idle` 为小正数（刚动过）拦下；`idle` 为负（时间戳比 `now` 还新，客户端
正在动）也拦下。

### 修复后的实测数据

| 指标 | v2.4 | v2.5 最终 |
|---|---|---|
| 移动期间的位置回传次数 | 483 次 | **20 次**（全在停手后）|
| 回传位置偏差 | 最大 440 客户像素 | **0**（20/20 精确）|
| 系统光标倒退 | 476 次 / 36k 行 | **回弹体感消失** |
| 节流窗口 | 无限流 | 2ms（≈500Hz）|

### 延迟在哪里

用户反馈「停下时略微延迟」。核算完整链路：

| 环节 | 耗时 | 说明 |
|---|---|---|
| 局域网传输 | **0.1~2ms** | 千兆直连，确实很小 |
| 服务端映射 + 节流 | 0~2ms | 2ms 窗口 |
| `CGEventPost` 投递 | 0.1~1ms | 积压已解决 |
| **画面抓取（60fps）** | **0~16.7ms** | 帧间隔是硬下限 |
| **H.264 编码 4K** | **5~20ms** | 最大头，软件编码 |
| 传输 4K 帧 | 1~5ms | |
| 客户端解码渲染 | 5~15ms | |

**关键**：光标位置包独立发送（2~4ms 就到），但**光标是画在画面上的**，
所以体感延迟等于**画面延迟**，不是位置包延迟。再怎么优化位置包，停手后
仍会感觉有一点滞后 —— 那是在等下一帧画面。

想进一步降低，方向是提高帧率（`FREERDP_SHADOW_FPS`，默认 60）或降分辨率。

### 取证开关

```bash
FREERDP_SHADOW_MAC_POINTER_LOG=1 ./MacRDP
```

每次鼠标移动打一行 `[ptr]`，包含四个关键值：
`in=`（客户端发来的坐标）、`map=`（映射到显示器的点）、
`got=`（投递后系统光标真实位置）、`ptr=`（服务端认为客户端光标在哪）。

每次位置回传打一行 `[ptrout]`，含 `send=`（发出去的值）和
`src=`（用的是 `pend` 还是 `post`）。**排查时把两项对照，就能定位断在哪一环。**

> 注意：多线程共享 FileHandle 写日志不是原子的，日志行可能被截断交错。
> 不能靠「某行缺失」推断逻辑未执行 —— 这点坑过一次。

---

## 鼠标跟手：指针坐标按客户端会话尺寸换算（v2.4）

**症状**：快速甩动鼠标时，Windows 上看到的指针走得比实际距离短。
用户实测「移动 5cm，指针只走了 3cm」，且**松手后的最终落点也是错的**。

### 根因

RDP 的鼠标指针事件里，坐标是**客户端自己会话桌面**的坐标系
（`settings` 里的 `DesktopWidth/Height`），**不是服务端 surface 的坐标系**。

两者绝大多数时候相等，但**不一定**：

- 服务端换 surface 尺寸要走 `MessageQueue → 子系统线程 → shadow_screen_resize`，这中间有时差；
- 客户端尺寸没能被接受时（比例不合适、超过像素上限），surface 会停在旧尺寸。

一旦 surface 小于客户端会话，`mac_shadow_point()` 用 surface 尺寸去解读客户端坐标，
**整段位移就被按比例缩放**：

```
surface 2240，客户端 3840
→ 每移动 5cm，指针只走 5 × 2240/3840 = 2.9cm ≈ 3cm
```

距离越远偏得越多，而且落点不会自愈 —— 与实测完全吻合。

### 修法

`mac_shadow_point()` 增加 `srcW/srcH` 参数：拿到客户端会话尺寸就按它换算，
拿不到才退回 surface 尺寸。核心是把客户端坐标空间**连同它的黑边**一起折算到
surface 坐标空间，之后就完全走原来那套换算：

```c
const CGFloat kx = cw / MAX(sw, 1.0);   // sw == cw 时 kx == 1
const CGFloat surfX = contentLeft + (x - contentLeft) * kx;
```

`sw == cw` 时公式逐字退化成 v2.3 的行为 —— 有数值回归守着这一点：

| 场景 | 与 v2.3 的最大差异 |
|---|---|
| surface 与客户端尺寸一致（绝大多数情况） | **0.000000000 点** |
| 不一致（surface 2240 / 客户端 3840） | 旧实现到中点就顶到屏幕边缘，位移被吞；新实现全程线性、满量程覆盖 |

### 顺带修掉的一个隐性 bug

`mac_shadow_set_surface_size()` 里的早退判定原本是：

```c
const CGRect before = mac->config.destination;
mac_shadow_layout_content(mac, width, height);   // 只改 contentXxx，不碰 config.destination
const BOOL layoutSame = ... && CGRectEqualToRect(before, mac->config.destination);
```

`layout_content()` 不动 `config.destination`，所以那是**拿旧值和自己比，恒为真**。
后果：surface 尺寸没变、而显示器 `bounds` 变了（切换显示器输入源、插拔、改分辨率）时，
函数直接返回什么都不做 —— 输入映射用的 `contentXxx` 已经按新显示器算好，
而画面还按旧矩形输出，两者用了不同的几何。现在先算出新的 destination 再比。

### 排查手法

试过并**排除**的方向（都有实测证据，别再重复走）：

| 方向 | 结论 |
|---|---|
| `CGEventPost` 吞事件 | **不吞**。连发 5000 个零间隔事件最终全部到位，误差 0.00 |
| 事件积压 | 只积压不丢失，800 个零间隔约 200ms 排空；间隔 ≥200µs（≤5kHz）就零积压 |
| 坐标映射数学 | `scaleX == scaleY`，满量程 100% |
| 坐标单位（点 vs 像素） | 是逻辑点，`CGEventBounds` 与 `CGEventPost` 同单位，无 2 倍误差 |
| 消息队列扩容 | `realloc` 扩容，不丢事件 |
| 帧缓存策略 | 只留最新帧 + 脏区并集，不丢内容 |
| 编码器自适应降帧 | 只有 Win/X11 子系统调 `preferred_fps`，Mac 不调，无影响 |

留了一个**可开关的取证日志**，默认关闭：

```bash
FREERDP_SHADOW_MAC_POINTER_LOG=1   # 每个鼠标移动打一行
```

输出形如（`src` 与 `cf` 不等就是上面那个尺寸不匹配的场景）：

```
[ptr] in=(1920,1080) src=3840x2160 map=(959.8,504.8) got=(959.5,504.0)
      ptr=(959,504) cf=2240x1400 pic=2240x1260@0,70 bounds=1920x1080 <<< SIZE MISMATCH
```

四个坐标一对照就知道断在哪一环：`in` 与 `map` 不成比例 → 映射问题；
`map` 与 `got` 差得多 → 投递被吞；`ptr` 与 `map` 对不上 → 被光标回传覆盖。

---

## 画面比例：等比缩放 + 只留一对黑边（v2.3）

v2.2 及之前是「让 Mac 的显示器去切分辨率，尽量贴合客户端」。v2.3 换掉了这条路 ——
**不再碰物理显示模式，改由 ScreenCaptureKit 把画面等比缩放后放进客户端尺寸的画布里**。

### 为什么必须换

上一版留下的「物理上限」其实是死胡同，这次把它证死了。

枚举本机面板支持的全部显示模式（`CGDisplayCopyAllDisplayModes`）：

| 宽高比 | 模式数 |
|---|---|
| 0.889（竖屏） | 4 |
| 1.250（5:4） | 3 |
| 1.333（4:3） | 63 |
| 1.778（16:9） | **291** |
| **1.600（16:10）** | **0** |

而 16:10 的笔记本（客户区 2240×1400）正是最常见的客户端。
**面板上一个 16:10 模式都没有，切模式永远配不上。**

于是 v2.2 的真实效果是：`mode_for()` 只能退选一个 16:9 的模式，
比例没配上、屏还黑了一下、黑边一个没少 —— 客户端里是 1920×1080 原样塞在
2240×1400 中间，**四周各留约 160px 黑边**。

### 现在怎么做的

```
显示器 1920x1080 (16:9)
        |   (1) ScreenCaptureKit 等比缩放，放进 destinationRect
        v
surface 2240x1400 (16:10)          <- (2) RDP 桌面尺寸 = 客户端尺寸
        |      +----------------+
        |      |  画面 2240x1260 |     <- (3) 上下各 70px 由 SCK 补黑
        |      +----------------+
        v
客户端窗口 2240x1400               <- 长边贴满，只有上下有黑边
```

缩放倍数取 `min(scaleX, scaleY)` —— 小的那个才能保证画面不溢出，
而被它用满的那一维就贴边了：

```c
const double scale = MIN((double)width / bounds.size.width,
                         (double)height / bounds.size.height);
contentWidth  = lround(bounds.size.width  * scale);
contentHeight = lround(bounds.size.height * scale);
contentLeft   = (width  - contentWidth)  / 2;   /* 居中 */
contentTop    = (height - contentHeight) / 2;
```

16:9 屏 → 16:10 窗口：scaleX=1.167 < scaleY=1.296，取 1.167
→ **宽度贴满（左右 0 黑边），上下各留 70px**。

### 实测验收（像素级，不是「看着差不多」）

按完全相同的算法与 `SCStreamConfiguration` 抓真实帧，在内存里逐像素量黑边。
本机 1920×1080 面板：

| 客户端 | 画面位置与大小 | 上/下/左/右黑边 | 画面比例 |
|---|---|---|---|
| **2240×1400** (16:10) | 2240×1260 @ (0,70) | **70 / 70 / 0 / 0** | 1.7778 |
| 1920×1080 (同尺寸) | 1920×1080 @ (0,0) | 0 / 0 / 0 / 0 | 1.7778 |
| 1920×1440 (4:3) | 1920×1080 @ (0,180) | 180 / 180 / 0 / 0 | 1.7778 |
| 1600×1280 (5:4) | 1600×900 @ (0,190) | 190 / 190 / 0 / 0 | 1.7778 |
| 2560×1080 (超宽) | 1920×1080 @ (320,0) | 0 / 0 / 320 / 320 | 1.7778 |

6 个用例全部满足：一对边黑边为 **0**、留下的那对边上下（或左右）对称、
黑边像素纯黑、画面比例恒为 1.7778。

**注意**：16:9 的屏配 16:10 的窗口，黑边在**上下**而不是左右 ——
因为 16:9 更宽，宽度先贴满。但语义和你说的完全一致：长边贴上，只留一对边。

### 顺带的好处：连上/断开都不再闪屏

既然完全不碰物理模式，Mac 自己的屏幕就不会再黑一下了。

### 输入坐标也跟着换算

surface 坐标不再线性等于显示器坐标，所以输入和光标要按内容区偏移与比例映射：

```c
px = bounds.origin.x + (x - contentLeft) * (bounds.size.width  / contentWidth);
py = bounds.origin.y + (y - contentTop)  * (bounds.size.height / contentHeight);
```

画面外的黑边区域会被夹到屏幕边缘，不会把点击送到屏幕外。

### 还是做不到的

| | Windows RDP | MacRDP（shadow） |
|---|---|---|
| 桌面来源 | 服务端**合成**任意尺寸的虚拟桌面 | **镜像**物理屏幕的像素 |
| 任意宽高比 | 可以 | 不行 —— 画面必然等比，多出来的补黑 |

真正的「任意分辨率虚拟桌面」要用 FreeRDP 的 **RAIL / 虚拟显示器**模式，
那是另一套架构。本项目基于 shadow 模式做不到 —— 但「比例正确 + 长边贴满」
已经做到了，这基本就是 shadow 架构能给的上限。
---

## 技术实现要点

想了解细节或者想改代码，看这几处：

| 关注点 | 位置 |
|--------|------|
| 服务启停、lsof 取会话、认证方式选择 | `src/ServerController.swift` |
| 界面布局、连接来源展示 | `src/ContentView.swift` |
| 窗口创建、菜单栏图标 | `src/main.swift` |
| 抓屏延迟补丁 | `patches/` |
| 图标生成（SVG → icns） | `tools/make-icon.swift`、`tools/svgpath2cg.py` |

几个踩过的坑，写在这里省得你重踩：

- **认证方式只有两种，不能都要。** 开 `/sec:nla` 就走 SAM 文件校验 NTLM 哈希；
  `/sec:tls` 才走 PAM。看 `shadow_client.c` 的判断是
  `if (authentication && !(NlaSecurity || ExtSecurity))` 才调 PAM ——
  **开了 NLA 反而进不去 PAM**。而 FreeRDP 的帮助文本说「要 PAM 就加 `-sec-nla`」是**反的**。
- **不能用 AVC 编码。** Windows 客户端返回的 flags 是空的，FreeRDP 乐观假定支持 AVC，
  发过去的 H.264 帧客户端解不了 → 黑屏或闪退。用 `+gfx-progressive` 才是通用解。
- **`freerdp-shadow-cli` 的 stdout 块缓冲。** 接到管道上会攒够 4KB 才 flush，
  GUI 一行日志都收不到。必须直接重定向到文件，GUI 再去读文件。
- **macOS 双栈会重复报同一个连接。** 一次连接产生 IPv4 + IPv6 两条 ESTABLISHED 记录，
  统计会话数必须按对端地址去重，并把 `::ffff:` 前缀剥掉归一化。

更详细的排查记录在 [DEVELOPMENT.md](DEVELOPMENT.md)。

---

## 已知限制

- **声音不传。** 目前只传画面和剪贴板。需要声音得改 FreeRDP 的 audio redirection，没做。
- **不能多显示器分别映射。** Windows 端会看到一个合并的大桌面。
- **画面比例必然等比，多出来的地方补黑边。** 这是 shadow 架构（镜像物理屏）
  的固有约束。比如 16:9 的 Mac 屏配 16:10 的笔记本，上下各留一条黑边 ——
  v2.3 起保证「长边贴满、只留一对边、比例绝不变形」，但填满整个窗口做不到。
  要真正填满，得让客户端的宽高比与 Mac 显示器一致。
- **需要 macOS 26+。** 因为用了 ScreenCaptureKit 的新接口；低版本没测。
- **没做公证（notarization）。** 首次打开要手动绕过 Gatekeeper。
  真要做需要苹果开发者账号（$99/年）。
- **只有 Apple Silicon 的构建脚本。** Intel 需要改 `-target` 参数。

---

## 安全说明

远程桌面服务本身是有风险的。请认真读这几条：

1. **务必用强密码。** 服务暴露在公网，密码就是唯一防线。加密连接也扛不住弱口令。
2. **不要用默认端口。** 改成 3389 之外的值能挡掉大量自动化扫描。
3. **用完就停。** 界面上的「停止」按钮就是为了这个。长期挂着没有意义。
4. **信任网络。** 不要在公共 Wi-Fi 环境下开着服务。IPv6 直连意味着没有 NAT 挡在中间。
5. **本项目不做任何数据上传。** 没有遥测、没有统计、没有回连任何服务器。
   代码全在这里，可以自己读。

---

## 常见问题

<details>
<summary><b>连上了但黑屏</b></summary>

- 检查屏幕录制权限是否给了（系统设置 → 隐私与安全性 → 屏幕录制）
- Mac 是否处于睡眠状态？合盖/休眠时显示器关闭，抓屏必然失败
- Windows 端编解码器问题：mstsc 里关掉「体验 → 检测连接质量」自动调整试试
</details>

<details>
<summary><b>连不上（超时）</b></summary>

按顺序查：

```bash
# Mac 上：服务真的在监听吗
lsof -nP -iTCP:3389 -sTCP:LISTEN

# Windows 上：端口通吗
Test-NetConnection -ComputerName <地址> -Port 3389
```

- 监听正常但端口不通 → 防火墙（见[网络怎么通](#网络怎么通)）
- 端口通但认证失败 → 用户名/密码不对，注意要用 **Mac 的登录名**，不是 Apple ID
</details>

<details>
<summary><b>提示「Apple 无法验证 MacRDP.app」</b></summary>

这是 Gatekeeper 在拦。原因：本项目用的是 adhoc 或 Apple Development 签名，
**不是 Developer ID 签名 + 公证**，而后者需要付费开发者账号。

绕过方法：右键点 App → 「打开」→ 弹窗里再点「打开」。
或者命令行 `xattr -dr com.apple.quarantine /Applications/MacRDP.app`。

只要不是从网络下载的（比如自己编译的），不会有这个提示。
</details>

<details>
<summary><b>画面卡 / 帧率低</b></summary>

- 检查是不是走了软件编码。日志里应该有 VideoToolbox 相关字样
- 码率可以调：默认 80Mbps，宽带不够就降
- IPv6 链路质量差也是常见原因，`ping -6` 看丢包
</details>

<details>
<summary><b>重启后要重新给屏幕录制权限</b></summary>

说明 App 是 adhoc 签名的。adhoc 签名的 cdhash 每次编译都变，TCC 认不出来就是新 App。

解法：
- 装一个 Apple Development 证书（免费，有 Apple ID 就能申请），`build-app.sh` 会自动用
- 或者打包一次就别再重编译了
</details>

<details>
<summary><b>能在 Intel Mac 上用吗</b></summary>

理论上可以，改 `build-app.sh` 里的 `-target arm64-apple-macosx26.0` 为
`x86_64-apple-macosx26.0`，FreeRDP 也要重新编译。但没验证过，
ScreenCaptureKit 在 Intel 上的行为可能不同。
</details>

---

## 项目结构

```
mac-rdp/
├── README.md                 ← 你正在看的
├── DEVELOPMENT.md            ← 开发踩坑记录（1185 行，很详细）
├── build-app.sh              ← 构建 MacRDP.app
├── package-dmg.sh            ← 打包成自包含 DMG
├── run-shadow.sh             ← 命令行版启动脚本（跳过 GUI，调试用）
├── src/
│   ├── main.swift            ← 入口、窗口、菜单栏
│   ├── ServerController.swift ← 核心逻辑（启停、lsof、认证）
│   ├── ContentView.swift     ← SwiftUI 界面
│   └── legacy-launcher.sh    ← 最早的纯 bash 启动器（历史遗留）
├── patches/
│   ├── 0001-mac-shadow-full.patch
│   ├── mac_shadow.c.patched  ← 打补丁后的完整文件（方便对照）
│   └── README.md
├── tools/
│   ├── make-icon.swift       ← 生成 AppIcon.icns
│   └── svgpath2cg.py         ← SVG 路径转 CGPath
├── assets/                   ← 图标素材
└── win/
    └── MacRDP.rdp            ← Windows 端预配置好的 mstsc 配置
```

---

## 许可

代码 MIT。FreeRDP 本身是 Apache 2.0，使用时请遵守其许可。

本项目与 FreeRDP 官方无关，是第三方封装。