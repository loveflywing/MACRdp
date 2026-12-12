# FreeRDP shadow 补丁集

针对 upstream **FreeRDP 3.34.2** 的 `server/shadow/` 目录，修八类互相独立的缺陷。

**只打一个补丁就够了** —— `0001` 是全量补丁，改 5 个文件：

```bash
cd /path/to/FreeRDP-3.34.2
patch -p1 < 0001-mac-shadow-full.patch
```

> 早期是拆成 0001/0002/0003 三个补丁分步打的。从 **v2.8** 起已合并为一个：
> 分步补丁的路径前缀不一致（`-p0` 与 `-p1` 混用）、且必须按顺序全打，
> 少打一个就静默缺功能，实际是维护负担。旧的 `0002`/`0003` 已移入
> `obsolete/`，**不要再用**。
>
> 补丁以 **源码包原版** 为基准（`FreeRDP-3.34.2.tar.gz` 解出来的文件）。
> 已验证：在干净源码上 `patch -p1` 干净应用（无 fuzz），
> 结果与工作版本**字节级一致**（逐文件 `diff` 比对 5 个文件，全部 OK）。
>
> ⚠️ **生成补丁时基线必须是真的源码包原版。** 曾经踩过一次：拿工作目录里
> 残留的 `mac_shadow.c.orig` 当基线，而那个文件已被更早的改动污染（含 FPS 补丁、
> 但缺其他补丁），生成出来的补丁会在应用后**静默丢掉 FPS 功能**。
> 判据：基线里不该有 `mac_shadow_fps` / `errno.h` 等本项目的东西。
> ```bash
> grep -c "mac_shadow_fps\|errno.h" mac_shadow.c   # 必须为 0
> ```

---

## 补丁清单

全部补丁按顺序应用（`-p1`，PATH 带 `a/` `b/` 前缀）：

| 补丁 | 内容 | 版本 |
|---|---|---|
| `0001-mac-shadow-full.patch` | **全量**：按需抓屏 / 熄屏可连 / 唤醒显示器 / 抓屏重试 / 等比缩放补黑边 / 指针坐标换算 / 光标回声抑制 / 帧率取证 | v2.1 – v2.8 |
| `0004-mac-videotoolbox-drop.patch` | VideoToolbox 丢帧未标记（`compressDropped`） | v2.9.1 |
| `0005-mac-requeue-dropped-damage.patch` | 编码器退回的脏区被无条件 clear 抹掉 → 搬回 `mac->pending` 并唤醒主循环 | v2.9.5 |
| `0006-mac-avc420-fullpaste.patch` | **AVC420 有变化就整屏贴回 `regionRects`** —— 残影根治。用自适应网格绕开协议上限 `RDPGFX_MAX_META_REGION_COUNT = 1080`，4K 自动用 128px 步长 | v2.9.6 – v3.0 |

`0001` 含以下 5 个文件：

| 文件 | 改的是什么 |
|---|---|
| `server/shadow/Mac/mac_shadow.c` | 主逻辑：按需抓屏 / 熄屏可连 / 唤醒显示器 / 抓屏重试 / 等比缩放补黑边 / 指针坐标换算 / 移动合并节流 / **光标回声抑制（v2.8）** / **帧率取证（v2.8）** |
| `server/shadow/Mac/mac_shadow.h` | 结构体字段：`captureRunning` / `vendor` / `model` / `contentWidth/Height/Left/Top` / `clientWidth/Height` / **`echoSuppress*`（v2.8）** / **`stat*`（v2.8）** |
| `server/shadow/Mac/mac_capture.m` | ScreenCaptureKit：显示器 ID 漂移兜底 / 失败日志降噪 / `destinationRect` + 背景色（黑边） |
| `server/shadow/Mac/mac_capture.h` | 抓屏配置结构体 |
| `server/shadow/shadow_encoder.c` | 编码器帧率上限（`maxFps` 不再写死 32） |

> 注意：`mac_capture.m` 与 `mac_shadow.h` 的改动原属旧 `0002`/`0003`，
> v2.8 起已并入 `0001`。

### 关于 `0006`（残影根治）

`libfreerdp/codec/h264.{c,h}` 两处改动：

```c
/* h264.c：detect_changes() 之后，只要有变化就把 regionRects 填满整屏 */
if (meta->numRegionRects > 0)
{
    /* 逐块 (0,0)-(nSrcWidth,nSrcHeight)，边缘按实际像素裁剪 */
    RDPGFX_H264_METABLOCK fresh = WINPR_C_ARRAY_INIT;
    if (allocate_h264_metablock(h264->QP, rects, &fresh, n))
    {
        free_h264_metablock(meta);
        *meta = fresh;   /* 先分配成功再替换，否则失败即整帧丢弃 */
    }
}
```

```c
/* h264.h：整屏刷新计时挂在上下文上，多客户端各算各的 */
UINT64 lastFullRefresh;
```

> 踩坑记录之一：反过来写（先 `free_h264_metablock` 再 `allocate`）会在分配失败时
> 让 `numRegionRects == 0`，该帧被当作「无变化」整帧丢弃，客户端直接卡死。

> 踩坑记录之二（v3.0）：块数上限 **1080 是协议常量**，不是性能取舍 ——
> ```c
> // channels/rdpgfx/rdpgfx_common.h:47
> #define RDPGFX_MAX_META_REGION_COUNT 1080
> ```
> 服务端写入与客户端解码两头硬校验。曾误改成 16384，4K（2040 块）被
> `rdpgfx_write_h264_metablock()` 以 `error 87` 拒绝 → 一帧都发不出去 →
> Windows 端报 **904**，连不进来。
>
> 正解是**自适应网格**：`regionRects` 的矩形不必是 64×64（那只是编码块粒度），
> 块数超了就放大步长 —— 4K 用 128px 网格 = 30×17 = 510 块，覆盖率仍 100%。
>
> **两条教训**：① 抄一个魔数前必须确认它在原处的语义；
> ② 别把协议常量当可调参数。

---

# 缺陷一：待机时一直显示「正在共享这台 Mac」

## 现象

服务一启动（哪怕一个人都没连），macOS 菜单栏就常驻：

> **MacRDP** 正在共享这台 Mac 的桌面

这个提示**关不掉** —— 它是屏幕录制隐私保护的强制提示，只要进程真的在抓屏就显示，
应用层没有任何 API 能屏蔽。

## 根因

`mac_shadow_subsystem_start()` 里无条件 `mac_capture_start()`，与有没有客户端无关。
另外 `mac_shadow_capture_restart()` 在显示器唤醒时也无条件重启抓屏。

## 改法

让「在抓屏」和「真的有会话」严格等价：

| 时机 | 行为 |
|---|---|
| `subsystem_start` | **不**抓屏，只打一条 `capture deferred until a client connects` |
| 第一个客户端连上 | `mac_shadow_ensure_capture()` 启动；失败则连接失败（避免给黑屏） |
| 最后一个客户端断开 | `mac_shadow_release_capture()` 停止并释放 |
| 流意外结束 | `on_stopped` 同步 `captureRunning = FALSE` |
| 显示器唤醒后 restart | 只有 `clients > 0` 才重启 |

### 不能用 `capture != nullptr` 判断是否在抓屏

init 阶段就 `mac_capture_new()` 建了对象但没 `start`，所以另加独立标记：

```c
/* mac_shadow.h */
BOOL captureRunning;   /* 抓屏是否真的在跑 */
```

---

# 缺陷二 & 三：熄屏 / 锁屏连不上

这是最纠缠的一块，**一共四处死因**，前两处让服务起不来，后两处让它起来了也抓不到画面。

| # | 位置 | 原代码 | 后果 | 修法 |
|---|------|--------|------|------|
| 1 | `mac_shadow_list_displays` | `CGGetActiveDisplayList()` | 屏幕睡了列表为空 → `no display found` → **服务起不来** | 改 `CGGetOnlineDisplayList()`，零尺寸时退回显示模式尺寸 |
| 2 | `mac_shadow_subsystem_init` | `if (!mac->capture) return -1` | 睡眠屏不在 `SCShareableContent` 里 → **服务起不来** | 降级为警告，连上再建 |
| 3 | `ensure_capture` 顺序 | 先检查 `CFDisplayIsAsleep` 后 `DeclareUserActivity` | 检查时还睡着就放弃，唤醒代码永远走不到 | 加 `wake_display()`，**先醒后抓** |
| 4 | `mac_shadow_check_displays` | 拿 Active 数量比 Online 的 `numMonitors` | **每秒**误判「显示器变了」→ 每秒拆建抓屏 → 撞上已释放上下文 | 同源比较 + 屏幕睡着时根本不查（见下） |

## 死因 4 的细节：一个把前面所有修复都废掉的隐形杀手

原代码：

```c
uint32_t count = 0;
CGGetActiveDisplayList(0, nullptr, &count);      // 数「活动」显示器
if ((count == mac->common.numMonitors) && ...)   // numMonitors 来自「在线」列表
    return;
mac_shadow_displays_changed();                   // 判定「换了显示器」，拆掉重建
```

**单位对不上。** 屏幕一睡，Active 是 0、`numMonitors` 还是 1，条件永远不成立，
于是**每个 1 秒周期都执行一次 `mac_capture_free()` + 重建**。
`ensure_capture()` 刚建好的 capture 会在 1 秒内被这个线程拆掉，
`startCapture` 撞上已释放的图形上下文 → `1003 (kCGErrorInvalidContext)`。

这就是为什么前面三处都修好了，日志里还是：

```
mac_capture_find_display: display 2 is not among the ones that can be captured
starting the screen capture: Start stream failed (CoreGraphicsErrorDomain 1003)
```

## 附带发现：`CGDirectDisplayID` 在唤醒瞬间会漂移

实测本机显示器从睡眠被叫醒的过程中：

```
10:35:04:605  displays changed: sharing display 26   ← ID 变成 26
10:35:05:880  displays changed: sharing display 2    ← 又变回 2
```

这不是「换了显示器」，是同一个面板的 ID 短暂漂移。
稳定的身份是 `CGDisplayVendorNumber` / `CGDisplayModelNumber`，所以：

- `mac_shadow_check_displays()` 里用 vendor+model+逻辑尺寸排除假变化
- `mac_capture_find_display()` 里按 ID 找不到时，退一步按 vendor+model 找
- `macShadowSubsystem` 新增 `vendor` / `model` 字段（原补丁 0003，已并入 0001）

---

# 缺陷四：抓屏启动没有重试

`mac_capture_new()` 成功 ≠ `mac_capture_start()` 成功。显示器刚醒的那一两秒，
`startCapture` 会返回 `1003`，因为底层图形上下文还在重建。

上游是 new → start，一次失败就整体放弃。改成 `mac_shadow_capture_open()`：
**new 和 start 一起重试，任一失败都丢掉对象重来**，最多 20 次 × 300ms（6 秒）。

```c
for (attempt = 0; attempt < 20; attempt++) {
    if (!mac->capture && !(mac->capture = mac_capture_new(&mac->config)))
        continue;                    // 显示器还不在可抓列表里
    if (mac_capture_start_quiet(mac->capture)) { mac->captureRunning = TRUE; return TRUE; }
    mac_capture_free(mac->capture);  // 起来了但失败：对象不能复用
    mac->capture = nullptr;
}
```

`ensure_capture()` 和 `capture_restart()` 共用这个入口，两处都有重试。

## 为什么要单独的 `mac_capture_start_quiet()`

重试期间的失败是**预期内**的，不该打 `ERROR`。原来 `mac_capture_wait()` 无条件打
ERROR，日志里一条正常重试看着像真崩了，用户报障时根本分辨不出来。
`_quiet` 版本改用 `WLog_DBG`，只有 20 次全失败才报 `ERR`。

---

# 缺陷五：重试期间只干等，不叫醒屏幕 —— 熄屏 20 次全失败

这一条是缺陷四的**延续 bug**：重试框架搭好了，但重试循环里什么都不做。

## 现象

锁屏 + 熄屏状态下，Windows 端输完密码：黑屏一会 → 鼠标指针不变色 → **退出**。
日志里正好 20 条：

```
[11:16:14:774] the display is not ready for capture yet (attempt 1)
...（每 320ms 一条，共 20 条）
[11:16:20:937] cannot start the capture after 20 attempts
[11:16:21]     客户端已断开
```

而同一台机器上、屏幕亮着时，同类连接是**成功**的（`capture started: a client is connected`）。

## 根因：两处判据都写错了

### (1) `CGDisplayIsActive()` 对幽灵 ID 也返回 true

本机实测（macOS 27 / Mac mini M6）—— 这是整条链最关键的一个事实：

| display ID | `IsActive` | `IsAsleep` | `PixelsWide` | `Bounds` |
|---|---|---|---|---|
| `2`（真实主屏） | **true** | false | 1920 | `{0,0,1920,1080}` |
| `9999`（**不存在**） | **true** | true | 0 | `{0,0,0,0}` |
| `26`（入睡瞬间的过渡 ID） | **true** | true | 0 | `{0,0,0,0}` |

`CGDisplayIsActive` 回答的是「这个 ID 在 CG 记录里算不算 active 条目」，
**不是**「这块屏现在亮着」。用它做判据等于把判据写成近似恒真，
于是 `wake_display()` 一进门就 `return TRUE` —— **日志里连一条 wake 都没有**。

正确判据是**有没有像素**：`CGDisplayPixelsWide/High != 0` 且 `Bounds` 非空。

### (2) 屏幕真睡时 `SCShareableContent` 返回 0 块屏

实测（`pmset displaysleepnow` 后连续采样 20 次，每次间隔 350ms）：

```
asleep=1 pixels=1920x1080 SCcount=0     ← 全程如此，pixels 不退化成 0
```

两个要点：

- `pixels` 仍然报 1920x1080（**只有幽灵 ID 才退化成 0**）—— 所以「按尺寸判断」
  在真睡状态下也救不了，必须靠 `SCcount`
- `mac_capture_new()` 内部要 `SCShareableContent` 拿可抓取显示器，
  `SCcount=0` 时必然返回 NULL，**等多久都不会自己出现**

## 改法：重试循环里持续唤醒

```c
for (attempt = 0; attempt < 20; attempt++) {
    if (attempt > 0) {
        Sleep(300);
        if ((attempt % 4) == 0)              // 每约 1.2 秒补一次
            mac_shadow_ask_display_to_wake(); // IOPMAssertionDeclareUserActivity
    }
    ...
}
```

`IOPMAssertionDeclareUserActivity(kIOPMUserActiveRemote)` 就是「远程用户按了一下键盘」。
实测效果（同一个进程内的轮询）：

| 时间 | `asleep` | `SCcount` |
|---|---|---|
| 唤醒前 | 1 | **0** |
| t=0.4s | 1 | **1** ← SC 先把屏交出来了 |
| t=1.3s | 0 | 1 |

注意 **SC 比 `asleep` 标志先就绪**（0.4s vs 1.3s）。所以判据必须看 SC / 像素，
不能等 `asleep` 归零 —— 那会白白多等 1 秒。

## 对照实验（这是根因判断的证据）

同一台机器、同样先 `pmset displaysleepnow`，只改「重试期间是否唤醒」：

| 重试期间 | 结果 |
|---|---|
| **只干等**（旧代码） | ❌ 20 次全失败 —— 与用户日志完全一致 |
| **每 4 次补一次唤醒**（新代码） | ✅ **第 5 次尝试、2.3 秒** 成功 `startCapture` |

## 附带改动：抓屏失败不再拒绝连接

原来 `client_connect()` 里：

```c
if (firstClient && !mac_shadow_ensure_capture(mac))
    return FALSE;        // ← 这里就是「黑屏一会然后退出」
```

抓屏起不来只影响「第一帧什么时候到」，不影响连接本身。改成失败也放行，
并 `SetEvent(lostEvent)` 让子系统线程每秒重试 `capture_restart()`：
客户端先停在黑窗口里，但**连接是活的**，屏一亮画面就补上。

---

# 缺陷六 & 七：屏幕比例对不上 —— 四周一圈黑边

这两条是同一个诉求的两半，**必须一起改**：先证明「切显示模式」这条路走不通，
再说清「服务端等比缩放」怎么做。

## 现象

Windows 笔记本是 16:10（客户区 2240×1400），Mac 是 16:9（1920×1080）。
客户端窗口里，Mac 桌面的**四边都有一圈黑边**（上下左右各约 160px），
画面还是 1920×1080 原样塞在中间，没有放大。

用户要的是：**保持比例等比放大，长边贴满，只留一对黑边**。

## 根因一：面板根本没有 16:10 模式

`mode_for()` 的思路是「找一个和客户端比例一致、且更大的显示模式」。
但本机面板枚举下来（`/tmp/aspect_probe.swift` 遍历 `CGDisplayCopyAllDisplayModes`）：

| 宽高比 | 模式数 |
|---|---|
| 0.889 | 4 |
| 1.250 | 3 |
| 1.333 (4:3) | 63 |
| **1.778 (16:9)** | **291** |
| 1.600 (16:10) | **0** |

**一个 16:10 都没有。** 所以对 2240×1400 这个 1.6:1 的客户端，
`mode_for()` 只能退而求其次选个 16:9 的（2048×1152），
结果就是「比例没配上、屏还黑了一下、黑边一个没少」。

**结论：靠切显示模式永远配不上客户端比例。**

## 根因二：`mstsc` 上客户端缩放不可靠

也考虑过「不动服务端，让客户端自己缩放」：

| 手段 | `mstsc` 全屏 | 结论 |
|---|---|---|
| Smart Sizing（智能调整大小） | **不生效** | ✗ |
| Dynamic Resolution（动态分辨率） | 仅 Windows App 支持 | ✗ |

服务端缩放才是唯一能保证所有客户端一致的路。

## 改法：surface 按客户端尺寸，画面交给 ScreenCaptureKit 等比缩放

不再动物理显示模式。改成分三层：

```
显示器 1920x1080 (16:9)
        │  ① ScreenCaptureKit 等比缩放，放进 destinationRect
        ▼
surface 2240x1400 (16:10)          ← ② RDP 桌面尺寸 = 客户端尺寸
        │      ┌──────────────┐
        │      │  画面 2240x1260 │      ← ③ 上下各 70px 由 SCK 补黑
        │      └──────────────┘
        ▼
客户端窗口 2240x1400               ← 长边贴满，只有上下有黑边
```

关键在 `SCStreamConfiguration` 的两个属性：

```objc
streamConfig.destinationRect = CGRectMake(left, top, contentWidth, contentHeight);
streamConfig.backgroundColor = <不透明黑>;   // 填充区颜色
```

### 布局算法：`min(scaleX, scaleY)` 正好就是「长边贴满」

```c
static void mac_shadow_layout_content(macShadowSubsystem* mac, UINT32 width, UINT32 height)
{
    const double scaleX = (double)width  / bounds.size.width;
    const double scaleY = (double)height / bounds.size.height;
    const double scale  = MIN(scaleX, scaleY);      /* ← 取小的那个 */

    mac->contentWidth  = lround(bounds.size.width  * scale);
    mac->contentHeight = lround(bounds.size.height * scale);
    mac->contentLeft   = (width  - mac->contentWidth)  / 2;   /* 居中 */
    mac->contentTop    = (height - mac->contentHeight) / 2;
}
```

为什么要 `MIN`：两个方向各自算出的缩放倍数，**小的那个才能保证画面不溢出**。
既然不能溢出，那被它「用满」的那一维就贴边了，另一维自然留白。
16:9 屏 → 16:10 窗口：scaleX=1.167 < scaleY=1.296，取 1.167 → 宽度贴满、上下留黑。

### 三个必须知道的实测事实

这三条都是探针跑出来的，不是推断：

**(1) 脏矩形用的是输出坐标，不是源坐标**

`/tmp/dirty_probe.swift`：源窗口放在 (300,200,240×160)，输出 2240×1400 时，
脏区报 `(x=350 y=910 w=280 h=156)` —— 正是缩放后的位置。

**所以 `mac_shadow_send_frame()` 的增量拷贝逻辑一行都不用改。** 这是最大的风险点，已排除。

**(2) `backgroundColor` 是 `assign` 语义，会 use-after-free**

`SCStreamConfiguration.backgroundColor` 是 `unowned(unsafe)`：设进去不 retain，
而 `SCStream` 初始化时才 `CGColorCreateCopy` 它。如果设完立刻 release：

```
EXC_BAD_ACCESS (SIGSEGV)
  objc_retain
  CGColorCreateCopy
  -[SCStreamConfiguration copyWithZone:]
  -[SCStream initWithFilter:configuration:delegate:]
  mac_capture_new
```

必须把引用存进 `struct mac_capture`，等流销毁后再 release：

```c
struct mac_capture {
    ...
    CGColorRef backgroundColor;   /* 活到流销毁 */
};
```

**(3) 不设 `backgroundColor` 时填充区是透明黑 RGBA(0,0,0,a0)**

surface 是 `PIXEL_FORMAT_BGRX32`（忽略 alpha），看着就是黑，
但换个客户端做 alpha 混合就可能变成未定义颜色。**显式给不透明黑最稳。**

### 抓屏流必须跟着 surface 重建

这是另一个会踩的坑：抓屏流的输出尺寸是**建流时定死的**。
surface 从 1920×1080 改成 2240×1400 后，流还在按老尺寸出帧，
而那些帧会在 `mac_shadow_send_frame()` 的尺寸校验里被**静默丢弃** ——
表现是「连上了，但一直黑屏」。

所以 `mac_shadow_set_surface_size()` 在尺寸或布局变化、且本来就在抓屏时，
必须 `mac_shadow_capture_restart()`：

```c
if (lost && mac->capture && mac->captureRunning)
    *lost = !mac_shadow_capture_restart(mac);
```

只在 `captureRunning` 时重建 —— 没客户端时不该顺手把录屏拉起来
（那会让菜单栏又出现「正在共享」）。

### 输入与光标必须排除黑边

surface 坐标不再线性等于显示器坐标了。要把 surface 点映射回显示器点，
得先减偏移、再乘比例：

```c
static CGPoint mac_shadow_point(const macShadowSubsystem* mac, UINT16 x, UINT16 y)
{
    scaleX = bounds.size.width  / contentWidth;
    scaleY = bounds.size.height / contentHeight;

    px = bounds.origin.x + (x - contentLeft) * scaleX;
    py = bounds.origin.y + (y - contentTop)  * scaleY;
    /* 再夹到 bounds 内：黑边上的点击不该跑到屏幕外 */
}
```

`mac_shadow_cursor_send_position()` 做反向映射，同理。

### 客户端记住尺寸

新增 `clientWidth` / `clientHeight`。显示器中途变化（合盖、插拔）后要重新套用，
否则客户端会突然收到一个别的尺寸的桌面。

### 顺手删掉的死代码

`mode_equal` / `mode_better` / `mode_for` / `mode_set` / `resize_worthwhile` /
`mode_hidpi` 六个函数（约 141 行）以及 `originalDisplay` / `originalMode` /
`clientMode` 三个字段，全部无用 —— 不再切模式了。留着只会误导后来人。

## 验收：像素级，不是"看着差不多"

`/tmp/verify_matrix.swift` —— 按完全相同的算法与 `SCStreamConfiguration` 抓真实帧，
在内存里逐像素量黑边。本机 1920×1080 面板的实测结果：

| 客户端 | 画面位置与大小 | 上/下/左/右黑边 | 画面比例 |
|---|---|---|---|
| **2240×1400** (16:10) | 2240×1260 @ (0,70) | **70 / 70 / 0 / 0** | 1.7778 |
| 1920×1080 (同尺寸) | 1920×1080 @ (0,0) | 0 / 0 / 0 / 0 | 1.7778 |
| 1920×1440 (4:3) | 1920×1080 @ (0,180) | 180 / 180 / 0 / 0 | 1.7778 |
| 1600×1280 (5:4) | 1600×900 @ (0,190) | 190 / 190 / 0 / 0 | 1.7778 |
| 1280×800 (16:10) | 1280×720 @ (0,40) | 40 / 40 / 0 / 0 | 1.7778 |
| 2560×1080 (超宽) | 1920×1080 @ (320,0) | 0 / 0 / 320 / 320 | 1.7778 |

**6/6 全部通过**，判据是四条同时成立：

1. 实测内容矩形与计划值误差 ≤ 2px（只允许取整差）
2. 有一对边黑边为 **0**（长边真的贴满了）
3. 留下的那对边左右/上下对称（画面居中）
4. 黑边像素**纯黑**（`borderMax = 0`），且画面比例恒定 1.7778

服务端日志也会打一行同源信息，排障先看它：

```
[mac_shadow_set_surface_size]: surface 2240x1400, picture 2240x1260 at (0,70): 140px borders
```

---

# 验证

## 修好前 vs 修好后（同一条链路，熄屏状态启动 + 客户端连入）

| 指标 | 修复前 | 修复后 |
|---|---|---|
| `displays changed` 刷屏 | **每秒 1 次** | **0** |
| 首次 `startCapture` | `1003` 一次即放弃 → 连接被踢 | `1003` 后重试，约 1.4s 成功 |
| 日志里的致命 ERROR | 有 | 无（重试期降为 DBG） |
| 熄屏连接结果 | ❌ 被踢出 | ✅ 连上并唤醒屏幕 |
| 屏幕状态变化 | `asleep=1` 保持不变 | `asleep=1` → `active=1 asleep=0` |
| 每次连接物理屏闪黑 | 1~2 秒 | **不闪**（不再切模式） |
| 2240×1400 客户端黑边 | 四周各 160px | **仅上下各 70px，左右 0** |
| 客户端画面比例 | 被拉伸/未填满 | **严格 16:9（1.7778）** |

关键日志（修复后，熄屏启动）：

```
[10:42:58:870] cannot create the capture now (the display may be asleep); it will be created when a client connects
[10:43:07]     客户端已连接：127.0.0.1（当前 1 个会话）
[10:43:16:005] mac_shadow_mode_follow: a client wants 2240x1400: the picture is scaled to fit, the display keeps its own mode
[10:43:16:006] mac_shadow_set_surface_size: surface 2240x1400, picture 2240x1260 at (0,70): 140px borders
[10:43:19]     客户端已断开，等待新连接
```

`mode_follow` 只在抓屏成功后才被调用 —— 它出现即证明抓屏通了。
而那行 `surface ... picture ... borders` 就是「黑边对不对」的直接依据：
`picture` 就是画面真正占的矩形，两侧剩下的就是黑边。

## ⚠️ 必须用带 TCC 授权的 App 测「客户端连上」这半边

用裸的 `freerdp-shadow-cli`（命令行起）测连接会得到：

```
starting the screen capture: timed out   ← 假的故障！
cannot start the capture
```

看起来像补丁引入回归，其实是**测试方法错了**：裸进程没有屏幕录制授权，
`SCStream startCapture` 必然等 10 秒超时。走 MacRDP.app 才正常。

**结论：验证屏幕捕获相关改动，必须走有 TCC 授权的 App 路径。**

裸二进制唯一能可靠验证的是**不涉及抓屏**的部分 —— 比如 `displays changed` 触发频率：

```bash
# 修复前每秒 1 条，修复后 0 条
grep -c "displays changed" /tmp/smoke.log
```

## 最可靠的验证：看菜单栏图标，别猜日志

日志有缓冲、有过滤，空输出既可能是"没错误"也可能是"没刷出来"。

| 状态 | 菜单栏共享图标 |
|---|---|
| 无会话 | ❌ 没有 |
| 会话进行中 | ✅ 出现 |
| 断开后 | ❌ 消失 |

```bash
sdl-freerdp /v:127.0.0.1:3389 /u:<user> /p:<pass> /cert:ignore /timeout:120000 &
screencapture -x -R 0,0,1920,40 during.png    # ESTABLISHED 后立刻截
```

---

# 重新应用

```bash
cd /path/to/FreeRDP-3.34.2

# 全量补丁，一个就够（-p1，路径带 a/ b/ 前缀）
patch -p1 < /path/to/mac-rdp-public/patches/0001-mac-shadow-full.patch

mkdir -p build && cd build
cmake .. -DCMAKE_INSTALL_PREFIX="$HOME/Applications/freerdp" -DWITH_SERVER=ON -DWITH_SHADOW=ON
make -j8 freerdp-shadow-cli
make install
```

`make install` 是必须的 —— App 通过 `DYLD_LIBRARY_PATH` 在
`$HOME/Applications/freerdp` 找库，只 build 不 install 会用到旧库。
换位置用 `FREERDP_PREFIX=<目录>` 告诉 App。

> ⚠️ **`package-dmg.sh` 是从 `~/Applications/freerdp` 拷库的，不是从一个项目目录。**
> 所以「改完源码只 build、没 install」会打出一个**版本号是新的、代码是旧的**的包 ——
> 而且完全没有任何报错。这个坑真的踩了（v2.3 首发包就是这样发出去的）。
>
> 现在 `package-dmg.sh` 里加了一道**运行时校验**：先检查源库是否包含
> `picture %ux%u ... borders` 这个 v2.3 标识串，不包含就直接报错退出。
> 手动核对也可以：
>
> ```bash
> strings ~/Applications/freerdp/lib/libfreerdp-shadow-subsystem3.3.dylib \
>   | grep "picture %"      # 必须有输出
> ```

## 改完源码后必须重跑 package-dmg.sh

`build-app.sh` 开头会 `rm -rf` 整个 App 包，**内嵌的 FreeRDP 库会一起没了**。
顺序必须是：

```bash
./build-app.sh && ./package-dmg.sh
```

只跑 `build-app.sh` 得到的是「找不到 shadow 服务端」的包。

---

## 端到端：进程存活 + 日志命中，缺一不可

像素级验证（上一节）证明「算法与 SCK 行为」是对的，但它不经过 RDP 链路。
端到端还要确认两件事：

| 检查项 | 怎么看 |
|---|---|
| 服务端**没崩** | 连接后 3389 仍在 LISTEN；`~/Library/Logs/DiagnosticReports/` 没有新 `.ips` |
| 新逻辑**真跑了** | 日志里有 `mac_shadow_set_surface_size: surface ... picture ...` |

这两条同时成立，才说明改动在真实链路里生效。
只看「连上了」不够 —— 帧尺寸不符时是**静默丢弃**，客户端表现就是黑屏。

---

# 副作用

- **首帧延迟**：客户端连上后才有第一帧，多几十毫秒（等 `mac_capture_start`）。感知不到。
- **重连正常**：抓屏释放后 `ensure_capture()` 会重建，重连自动恢复。
- **熄屏连接会点亮屏幕**：这是必要代价 —— 不亮就没有像素可抓。
  锁屏状态保持不变，不会替你解锁。
- **显示器睡眠时不检测变化**：这是刻意的。睡着就是睡着，没有任何"变化"可言，
  而所有基于 `CGDisplayIsActive` 的判断在这个状态下都是错的。
- **物理显示模式不再变了**：连接/断开都不切分辨率，屏幕不再闪。
  代价是桌面尺寸不再等于物理分辨率 —— 但客户端看到的画面比例是**严格正确**的。
- **非等比的空间会被补黑**：16:9 屏配 16:10 窗口时上下各留一条黑边。
  这是「保持比例」的必然结果，不是缺陷。想彻底消除，得让客户端分辨率的
  宽高比与显示器一致（这次能做到，但用户明确说留黑边可接受）。
- **surface 内存按客户端尺寸算**：新增 `MAC_SHADOW_MAX_SURFACE_PIXELS`
  （16M 像素）上限，`width*height*4` 的缓冲区不会被客户端要的超大尺寸吃光。
  超过上限的尺寸被拒绝，保持原尺寸。- **指针坐标按客户端会话尺寸换算（v2.4）**：`mac_shadow_point()` 多两个参数。
  `srcW/srcH` 与 `contentWidth/Height` 相等时系数为 1，行为与 v2.3 逐点相同
  （数值回归最大差异 `0.000000000` 点）。只有两者不等时才启用折算。

---

# 缺陷八：快速甩动鼠标，指针落点偏移（v2.4）

## 现象

Windows 端（mstsc）快速甩动鼠标，指针走的路程比实际操作短：
**移动 5cm 只走 3cm**，而且**松手后的最终落点也是错的**。

## 根因

RDP 鼠标事件里的坐标是**客户端自己会话桌面**的坐标系
（`settings` 的 `DesktopWidth/Height`），**不是服务端 surface 的坐标系**。

两者通常相等，但会不等：

- 换 surface 尺寸要走 `MessageQueue → 子系统线程 → shadow_screen_resize`，中间有时差；
- 客户端尺寸不被接受时（比例不合适、超过 `MAC_SHADOW_MAX_SURFACE_PIXELS`），surface 停在旧尺寸。

一旦 surface 小于客户端会话，`mac_shadow_point()` 拿 surface 尺寸去解读客户端坐标，
**整段位移被按比例缩放**：

```
surface 2240，客户端 3840
→ 移动 5cm，指针只走 5 × 2240/3840 = 2.9cm ≈ 3cm
```

距离越远偏得越多，落点不会自愈 —— 与实测吻合。

## 改法

```c
/* 把客户端坐标空间连同它的黑边一起折算到 surface 空间 */
const CGFloat kx = cw / MAX(sw, 1.0);
const CGFloat surfX = contentLeft + (x - contentLeft) * kx;
```

`sw == cw`（绝大多数情况）时 `kx == 1`，公式逐字退化成 v2.3 行为。

同时修掉 `mac_shadow_set_surface_size()` 的早退判定：原本

```c
const CGRect before = mac->config.destination;
mac_shadow_layout_content(...);   /* 只改 contentXxx，不碰 config.destination */
... CGRectEqualToRect(before, mac->config.destination)   /* 拿旧值和自己比，恒真 */
```

导致 surface 尺寸没变、而显示器 `bounds` 变了时（切换显示器输入源、插拔、改分辨率）
函数直接返回，**输入用新几何、画面用旧几何**。改为先算新 destination 再比。

## 取证开关

```bash
FREERDP_SHADOW_MAC_POINTER_LOG=1
```

每个鼠标移动打一行，六个值一对照就知道断在哪一环：

```
[ptr] in=(1920,1080) src=3840x2160 map=(959.8,504.8) got=(959.5,504.0)
      ptr=(959,504) cf=2240x1400 pic=2240x1260@0,70 bounds=1920x1080 <<< SIZE MISMATCH
```

`in` 与 `map` 不成比例 → 映射问题；`map` 与 `got` 差得多 → 投递被吞；
`ptr` 与 `map` 对不上 → 被光标回传覆盖。
