# FreeRDP shadow 补丁集

针对 upstream **FreeRDP 3.34.2** 的 `server/shadow/Mac/` 目录，修四个互相独立的缺陷。
三个补丁合起来才是完整改动，缺任何一个都会重现某类故障。

```bash
cd /path/to/FreeRDP-3.34.2
patch -p0 < 0001-mac-shadow-full.patch
patch -p0 < 0002-mac-capture-display-id.patch
patch -p0 < 0003-mac-shadow-header.patch
```

> 补丁以 **源码包原版** 为基准（`FreeRDP-3.34.2.tar.gz` 解出来的文件）。
> 已验证：三个补丁在干净源码上 `patch -p0` 全部干净应用（无 fuzz），
> 结果与工作版本**字节级一致**。

---

## 补丁清单

| 文件 | hunk | 改的是 | 负责修 |
|---|---|---|---|
| `0001-mac-shadow-full.patch` | 19 | `mac_shadow.c` | 按需抓屏 / 熄屏可连 / 唤醒显示器 / 抓屏重试期间持续唤醒 / 分辨率跟随但避免无效闪屏 / 抓屏失败不踢客户端 |
| `0002-mac-capture-display-id.patch` | 4 | `mac_capture.m` | 显示器 ID 漂移兜底 / 失败日志降噪 |
| `0003-mac-shadow-header.patch` | 2 | `mac_shadow.h` | 新增 `captureRunning`、`vendor`、`model` 字段 |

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
- `macShadowSubsystem` 新增 `vendor` / `model` 字段（补丁 0003）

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

# 缺陷六：每次连接，Mac 自己的屏幕黑一下

## 现象

每次从 Windows 连上来，Mac 的物理屏都闪黑 1~2 秒；断开时再闪一次。

## 根因：为「同一比例稍微大一点」切了分辨率

```
[11:13:38] mode_follow: display 2: 2048x1152 HiDPI for a 2240x1400 client (was 1920x1080 HiDPI)
[11:13:43] mode_restore: display 2: back to 1920x1080 HiDPI
```

客户端 2240x1400 是 **1.6:1**，`mode_for()` 却选了 2048x1152（**16:9**）——
比例和当前的 1920x1080 **一模一样**。也就是说这次切换：

- 画质没变好（同比例）
- 黑边没减少（同比例）
- 只是把逻辑高度从 1080 抬到 1152
- 代价是**物理屏黑一下**（面板重新同步是硬件行为，无法避免）

## 改法：只在该切的时候切

```c
static BOOL mac_shadow_resize_worthwhile(curW, curH, newW, newH, clientW, clientH)
{
    /* 用对数比衡量比例偏离，对放大缩小对称 */
    curDev = fabs(log((curW/curH) / (clientW/clientH)));
    newDev = fabs(log((newW/newH) / (clientW/clientH)));

    if (newDev < curDev * 0.9)      return TRUE;  // 1. 比例明显更贴合 → 切
    if (gain(new, cur) >= 1.25)     return TRUE;  // 2. 像素明显更多 → 切
    return FALSE;                                  // 3. 否则别黑屏
}
```

判据跑过的用例（`mac_shadow_resize_worthwhile` 单元验证）：

| 当前 → 目标 | 客户端 | 判定 | 理由 |
|---|---|---|---|
| 1920x1080 → 2048x1152 | 2240x1400 | **跳过** | 同 16:9，比例无改善 |
| 1920x1080 → 2560x1440 | 2560x1440 | 切 | 像素增益 1.78× |
| 1920x1080 → 3840x2160 | 3840x2160 | 切 | 像素 4× |
| 1920x1080 → 1600x1200 | 1024x768 | 切 | 16:9 → 4:3，明显贴合 |
| 1920x1080 → 1680x1120 | 1500x1000 | 切 | 16:9 → 3:2，明显贴合 |
| 1920x1080 → 1950x1100 | 2240x1400 | **跳过** | 增益仅 1.03× |

实测结果：客户端 2240x1400 连入，全程 `UI Looks like: 1920 x 1080` 不变，
日志出现 `keeping 1920x1080 for a 2240x1400 client (switching to 2048x1152
would only flicker the screen)`，**物理屏不闪了**。

## 想要「填满整个客户端窗口」怎么办

这次改动让「比例相同、只是略大」不再切屏。如果你确实想让 Mac 桌面尺寸严格
等于客户端窗口（比如避免任何等比缩放），把客户端分辨率设成和 Mac 一致，
或者显式关掉这个启发式：

```c
// mac_shadow.c: mac_shadow_mode_follow() 里，把这段判断注释掉
if (!mac_shadow_resize_worthwhile(...)) { ... goto out; }
```

代价就是恢复「每连一次屏闪一下」。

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

关键日志（修复后，熄屏启动）：

```
[10:42:58:870] cannot create the capture now (the display may be asleep); it will be created when a client connects
[10:43:07]     客户端已连接：127.0.0.1（当前 1 个会话）
[10:43:16:005] mac_shadow_mode_follow: display 2: no mode for a 1920x1080 client   ← 抓屏已成功
[10:43:19]     客户端已断开，等待新连接
```

`mode_follow` 只在抓屏成功、开始调分辨率时才被调用 —— 它出现即证明抓屏通了。
客户端持续 12 秒被 `timeout` 杀掉，全程未被踢出。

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

for p in 0001-mac-shadow-full 0002-mac-capture-display-id 0003-mac-shadow-header; do
    patch -p0 < /path/to/mac-rdp-public/patches/$p.patch
done

mkdir -p build && cd build
cmake .. -DCMAKE_INSTALL_PREFIX="$HOME/Applications/freerdp" -DWITH_SERVER=ON -DWITH_SHADOW=ON
make -j8 freerdp-shadow-cli
make install
```

`make install` 是必须的 —— App 通过 `DYLD_LIBRARY_PATH` 在
`$HOME/Applications/freerdp` 找库，只 build 不 install 会用到旧库（这个坑踩过）。
换位置用 `FREERDP_PREFIX=<目录>` 告诉 App。

## 改完源码后必须重跑 package-dmg.sh

`build-app.sh` 开头会 `rm -rf` 整个 App 包，**内嵌的 FreeRDP 库会一起没了**。
顺序必须是：

```bash
./build-app.sh && ./package-dmg.sh
```

只跑 `build-app.sh` 得到的是「找不到 shadow 服务端」的包。

---

# 副作用

- **首帧延迟**：客户端连上后才有第一帧，多几十毫秒（等 `mac_capture_start`）。感知不到。
- **重连正常**：抓屏释放后 `ensure_capture()` 会重建，重连自动恢复。
- **熄屏连接会点亮屏幕**：这是必要代价 —— 不亮就没有像素可抓。
  锁屏状态保持不变，不会替你解锁。
- **显示器睡眠时不检测变化**：这是刻意的。睡着就是睡着，没有任何"变化"可言，
  而所有基于 `CGDisplayIsActive` 的判断在这个状态下都是错的。