# 已废弃的补丁（勿用）

这两个补丁的内容**已完全合并进** `../0001-mac-shadow-full.patch`（v2.8 起）。

| 文件 | 原用途 | 现状 |
|---|---|---|
| `0002-mac-capture-display-id.patch` | mac_capture.m 显示器 ID 匹配 | 已并入 0001 |
| `0003-mac-shadow-header.patch` | mac_shadow.h 结构体扩展 | 已并入 0001 |

## 为什么归档而不是删除

- 保留历史，便于追溯早期分步开发的思路。
- 文件名前缀 `0002`/`0003` 与 `0001` 并列时会让人误以为"要按顺序全打一遍"，
  而实际只打 0001 就够 —— 全打会因重复应用而失败。

## 现在的正确用法

```bash
cd <FreeRDP 源码目录>
patch -p1 < patches/0001-mac-shadow-full.patch
```

只需这一个。0001 是**全量**补丁，覆盖：

- `server/shadow/Mac/mac_shadow.c`   主逻辑（坐标/光标/帧率）
- `server/shadow/Mac/mac_shadow.h`   结构体与字段
- `server/shadow/Mac/mac_capture.m`  ScreenCaptureKit 抓屏
- `server/shadow/Mac/mac_capture.h`  抓屏配置
- `server/shadow/shadow_encoder.c`   编码器帧率上限
