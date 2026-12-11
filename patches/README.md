# FreeRDP shadow 补丁：抓屏推迟到有客户端时

## 现象

MacRDP 的 shadow server 一启动（哪怕一个人都没连），macOS 菜单栏 / 控制中心就常驻显示：

> **MacRDP** 正在共享这台 Mac 的桌面

面板里还有「停止共享」按钮。这个提示**关不掉** —— 它是 macOS 屏幕录制隐私保护的
强制提示，只要进程真的在抓屏就会显示，应用层没有任何 API 可以屏蔽。

结果就是：服务只是待机待命，却一直在对外宣称"正在共享"，既误导用户，
也让人觉得这台机器在被偷看。

## 根因

上游 FreeRDP 3.34.2 的 `server/shadow/Mac/mac_shadow.c`：

```c
static int mac_shadow_subsystem_start(rdpShadowSubsystem* subsystem)
{
    ...
    mac->thread = CreateThread(..., mac_shadow_subsystem_thread, ...);
    ...
    if (!mac_capture_start(mac->capture))   // ← 无条件启动抓屏
    {
        (void)mac_shadow_subsystem_stop(subsystem);
        return -1;
    }
    return 1;
}
```

**服务一启动就抓屏，与有没有客户端无关。** 而"正在抓屏"正是系统提示的触发条件。

顺带还有一处：`mac_shadow_capture_restart()` 在显示器睡眠后唤醒时也会无条件重启抓屏，
即使一个客户端都没有。

## 改法

让「在抓屏」和「真的有会话」严格等价：

| 时机 | 行为 |
|---|---|
| `subsystem_start` | **不**抓屏，只打一条 `capture deferred until a client connects` |
| 第一个客户端连上 | `mac_shadow_ensure_capture()` 启动抓屏；失败则连接失败（避免给黑屏） |
| 最后一个客户端断开 | `mac_shadow_release_capture()` 停止并释放 |
| 流意外结束（`on_stopped`） | 同步 `captureRunning = FALSE` 标记 |
| 显示器唤醒后 restart | 只有 `clients > 0` 才重启抓屏 |

### 一个必须注意的细节

**不能用 `mac->capture != nullptr` 判断"是否在抓屏"。**
`mac_shadow_subsystem_init()` 阶段就已经 `mac_capture_new()` 创建了对象，
但那时并没有 `start`。所以另加了独立标记：

```c
/* mac_shadow.h */
BOOL captureRunning;   /* 抓屏是否真的在跑 */
```

## 验证

用 `script -q` 捕获日志（直接重定向到文件会因为块缓冲看不到输出，这个坑之前踩过）：

```
[INFO][com.freerdp.server.shadow.mac] - [mac_shadow_subsystem_start]: capture deferred until a client connects
```

无客户端时起服务、观察菜单栏：**紫色"正在共享"图标消失**。

### ⚠️ 必须用带 TCC 授权的 App 测「客户端连上」这半边

我一开始用裸的 `freerdp-shadow-cli`（从命令行起）测连接，得到：

```
Client from 127.0.0.1 is activated (800x600@32)
mac_capture_log_error: starting the screen capture: timed out   ← 假的故障！
mac_shadow_ensure_capture: cannot start the capture
```

看起来像补丁引入了回归，但其实是**测试方法错了**：
裸进程没有屏幕录制授权，`SCStream startCapture` 必然等 10 秒后超时。
换成通过 MacRDP.app（有 TCC 授权）连同一个服务，日志变成：

```
[ui]: 客户端已连接（当前 1 个会话）
[ui]: 客户端已断开，等待新连接
```

**没有任何 capture 超时错误**，连接、抓屏、断开停抓屏全部正常。

**结论：验证屏幕捕获相关改动，必须走有 TCC 授权的 App 路径，
不能用命令行直接起的裸二进制 —— 否则会把权限问题误判成代码 bug。**

### 最可靠的验证方式：看菜单栏图标，别猜日志

日志有缓冲、有过滤，空输出既可能是"没错误"也可能是"没刷出来"，不能当证据。
**直接截菜单栏对比，用眼睛看**才是硬证据：

| 状态 | 菜单栏共享图标 |
|---|---|
| 无会话 | ❌ 没有 |
| 会话进行中 | ✅ 出现蓝色屏幕共享图标 |
| 断开后 | ❌ 消失 |

做法（连接期间截，别等客户端超时退出）：

```bash
# 起长连接
sdl-freerdp /v:127.0.0.1:3389 /u:<user> /p:<pass> /cert:ignore /timeout:120000 &

# 等 ESTABLISHED 后立刻截菜单栏
screencapture -x -R 0,0,1920,40 during.png
```

三条状态全部实拍确认过，这才是"按需抓屏生效"的完整证据。

## 文件

| 文件 | 说明 |
|---|---|
| `0001-mac-shadow-full.patch` | 统一 diff（含全部 4 组改动），可 `patch -p0` 打到源码 |
| `mac_shadow.c.patched` | 改完的完整源文件（73 KB），可直接替换 |

补丁包含四组改动：

1. **抓屏按需启动** —— 待命时不抓屏，消除「正在共享这台 Mac」常驻提示
2. **锁屏/熄屏可连** —— 详见下方「三处死因」
3. **分辨率跟随** —— 客户端尺寸变化时切换显示器模式，断开还原
4. **唤醒显示器** —— 客户端连入时若屏幕睡着，先叫醒再抓屏

## 锁屏/熄屏为什么连不上（三处死因）

这是最容易踩的坑，三个 bug 连环相扣：

| # | 原代码 | 后果 | 修法 |
|---|--------|------|------|
| 1 | `CGGetActiveDisplayList()` | 屏幕睡了列表为空 → `no display found` → **服务起不来** | 改 `CGGetOnlineDisplayList()` |
| 2 | init 里 `if (!mac->capture) return -1` | 睡眠屏不在 SCShareableContent 里 → **服务起不来** | 降级为警告，连上再建 |
| 3 | 先 `ensure_capture()` 后 `DeclareUserActivity()` | 检查时屏还睡着就放弃，唤醒代码永远走不到 | 加 `mac_shadow_wake_display()`，先醒后抓 |

**注意**：这不是「锁屏」的问题。锁屏画面 ScreenCaptureKit 本来就能抓，
真正抓不到的是**关掉的显示器**。锁屏通常伴随显示器休眠，两个现象叠在一起，
所以看起来像「锁屏就不能连」。

## 重新应用

```bash
cd /path/to/freerdp-src
patch -p0 < /path/to/mac-rdp/patches/0001-mac-shadow-full.patch
cd build
cmake --build . --target freerdp-shadow-cli -j8
cmake --install .
```

注意 `cmake --install .` 默认装到 `CMAKE_INSTALL_PREFIX`，本项目约定为
`$HOME/Applications/freerdp`（配置时传 `-DCMAKE_INSTALL_PREFIX=$HOME/Applications/freerdp`）。
App 通过 `DYLD_LIBRARY_PATH` 找那里，所以必须 install 而不是只 build。
换到别的位置也可以，用 `FREERDP_PREFIX=<目录>` 告诉 App 即可。

## 副作用

- **首帧延迟**：客户端连上后才有第一帧，比原来多几十毫秒（要等 `mac_capture_start`）。
  实测感知不到。
- **重连仍正常**：抓屏释放后 `mac_shadow_ensure_capture()` 会重建对象，重连自动恢复。
- 若显示器处于睡眠/关盖状态，连接会失败而不是给黑屏 —— 这是刻意的：
  抓屏本来就不可能成功，早失败比黑屏好。