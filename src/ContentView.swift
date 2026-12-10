import SwiftUI
import AppKit
import Combine

// MARK: - 设计令牌

/// 窗口尺寸（main.swift 初始化窗口时也要用，因此不设为 private）
enum T {
    static let cardRadius: CGFloat = 22
    static let spacing: CGFloat = 12
    /// 内容铺满 contentView（.fullSizeContentView 下 contentView 含标题栏区域），
    /// 所以上边距要把红绿灯那 32pt 让出来，否则头部会钻到按钮底下
    static let titlebar: CGFloat = 32
    static let compactH: CGFloat = 358
    static let expandedH: CGFloat = 566
    /// 有会话时「连接来源」会多占一段，窗口必须同步加高，否则内容溢出、
    /// 底部的开机启动开关和停止按钮会被挤出可视区（实测就是这么发现的）
    static let peersH: CGFloat = 90
    static let width: CGFloat = 420
}

// MARK: - 界面局部状态
//
// 为什么不用 @State：
//   macOS 27 SDK 的 SwiftUICore 里 `State` 同时存在老的结构体
//   `@propertyWrapper struct State<Value>` 和新的 `macro State()`。
//   名字解析会先撞上宏，而宏展开依赖 swift-plugin-server —— 当前构建环境
//   （沙箱内嵌套 sandbox-exec）无法启动它，宏展开直接失败。
//   StateObject / ObservedObject / Published / Binding / Environment 仍是普通
//   struct，不受影响，所以把「视图内的临时状态」放进一个小 ObservableObject
//   即可，行为与 @State 完全等价，且不依赖任何宏。

final class UIState: ObservableObject {
    @Published var showLog: Bool
    @Published var copied: Bool = false

    init() {
        // 环境变量 SHOW_LOG=1 时默认展开日志，便于排查问题
        showLog = ProcessInfo.processInfo.environment["SHOW_LOG"] == "1"
    }
}

// MARK: - 语义色

/// 状态色：跟随系统语义色，明暗主题自动切换
private func stateColor(_ s: ServerState) -> Color {
    switch s {
    case .running: return .green
    case .starting: return .orange
    case .stopped: return .secondary
    case .failed: return .red
    }
}

// MARK: - 主视图

struct ContentView: View {
    @ObservedObject var ctl: ServerController
    @StateObject private var ui = UIState()

    var body: some View {
        ZStack {
            backdrop
            VStack(spacing: T.spacing) {
                header
                heroCard
                if ui.showLog {
                    logCard.transition(.opacity.combined(with: .move(edge: .bottom)))
                } else {
                    Spacer(minLength: 0)
                }
                footer
            }
            .padding(.horizontal, 16)
            .padding(.top, T.titlebar + 6)
            .padding(.bottom, 16)
        }
        // 不写死高度：铺满 contentView，由 AppKit 负责窗口尺寸，
        // 这样不会出现「SwiftUI 内容比 contentView 矮 → 上下各留一半」的悬浮感
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(.smooth(duration: 0.3), value: ui.showLog)
        .animation(.smooth(duration: 0.3), value: ctl.state)
        .onChange(of: ui.showLog) { _, v in
            // 窗口高度由 AppKit 控制，视图改不动，通过通知请求父级同步
            postHeight()
        }
        // 有会话 ↔ 无会话之间切换时，「连接来源」出现/消失也会改变所需高度
        .onChange(of: ctl.stats.peers.count) { _, _ in
            postHeight()
        }
        .onChange(of: ctl.state) { _, _ in
            postHeight()
        }
    }

    /// 把「当前应该多高」告诉 AppKit。
    /// 为什么需要算而不是写死：日志面板展开(566) 和 连接来源出现(+90) 可以同时成立，
    /// 两者叠起来比单独任何一个都高；只按 showLog 决定高度就会漏掉这一档。
    private func postHeight() {
        NotificationCenter.default.post(
            name: .macRDPDesiredHeight,
            object: nil,
            userInfo: ["height": desiredHeight]
        )
    }

    private var desiredHeight: CGFloat {
        var h = ui.showLog ? T.expandedH : T.compactH
        if ui.showLog == false, !ctl.stats.peers.isEmpty {
            h += T.peersH
        }
        return h
    }

    // MARK: 背景

    /// 玻璃需要「有东西可以折射」才显得通透，纯色底会让 glassEffect 变成灰块
    private var backdrop: some View {
        ZStack {
            Color(nsColor: .windowBackgroundColor)
            LinearGradient(
                colors: [
                    Color.accentColor.opacity(0.10),
                    Color.clear,
                    Color.black.opacity(0.06)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            // 顶部高光，模拟光源
            RadialGradient(
                colors: [.white.opacity(0.14), .clear],
                center: .init(x: 0.5, y: -0.1),
                startRadius: 0,
                endRadius: 260
            )
        }
        .ignoresSafeArea()
    }

    // MARK: 顶部

    private var header: some View {
        HStack(spacing: 11) {
            ZStack {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(.ultraThinMaterial)
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(.white.opacity(0.20), lineWidth: 0.8)
                Image(systemName: "display")
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(ctl.state.isRunning ? .primary : .secondary)
                    .symbolEffect(.pulse, isActive: ctl.state.isRunning)
            }
            .frame(width: 38, height: 38)

            VStack(alignment: .leading, spacing: 2) {
                Text("MacRDP")
                    .font(.system(size: 15, weight: .semibold))
                HStack(spacing: 5) {
                    Circle()
                        .fill(stateColor(ctl.state))
                        .frame(width: 6, height: 6)
                    Text(stateText)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help(ctl.stats.peers.map(\.display).joined(separator: "\n"))
                }
            }

            Spacer(minLength: 8)

            Button {
                withAnimation(.smooth) { ui.showLog.toggle() }
            } label: {
                Image(systemName: ui.showLog ? "chevron.down" : "text.alignleft")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 28, height: 28)
                    .contentTransition(.symbolEffect(.replace))
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: .circle)
            .help(ui.showLog ? "收起日志" : "查看日志")
        }
    }

    private var stateText: String {
        switch ctl.state {
        case .stopped: return "未共享"
        case .starting: return "启动中…"
        case .running:
            // 区分「在监听」和「真的有人在用」，否则用户看不出会话是否活着
            guard ctl.stats.clients > 0 else { return "正在共享这台 Mac" }
            // 有 IP 就带上，一眼看清是谁连的；多个会话只报第一个 + 数量
            if let first = ctl.stats.peers.first {
                if ctl.stats.clients == 1 {
                    return "\(fmtIP(first.display)) 已连接"
                }
                return "\(fmtIP(first.display)) 等 \(ctl.stats.clients) 个连接"
            }
            return "\(ctl.stats.clients) 个会话进行中"
        case .failed(let m): return m
        }
    }

    /// 顶部那行只有约 26 个字符的宽度，完整 IPv6 塞不下会被系统吃掉尾部，
/// 反而看不到最关键的前缀。这里保留头尾、中间省略，鼠标悬停能看全。
    private func fmtIP(_ s: String) -> String {
        guard s.count > 22 else { return s }
        return String(s.prefix(14)) + "…" + String(s.suffix(5))
    }

    // MARK: 连接卡片（视觉主体）

    private var heroCard: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 6) {
                Text("连接地址")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                Spacer()
                Text("端口 \(Cfg.port)")
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        Capsule().fill(.primary.opacity(0.06))
                    )
            }

            HStack(spacing: 8) {
                Text(ctl.connectAddress)
                    .font(.system(size: 15, weight: .medium, design: .monospaced))
                    .foregroundStyle(ctl.state.isRunning ? .primary : .tertiary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .textSelection(.enabled)
                    .help(ctl.rawAddress)

                Spacer(minLength: 4)

                Button {
                    copyAddress()
                } label: {
                    Image(systemName: ui.copied ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(ui.copied ? Color.green : Color.secondary)
                        .frame(width: 26, height: 26)
                        .contentTransition(.symbolEffect(.replace))
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: .circle)
                .disabled(!ctl.state.isRunning)
            }

            Text("在 Windows 打开「远程桌面连接」，粘贴此地址即可")
                .font(.system(size: 10.5))
                .foregroundStyle(.tertiary)

            // 备用地址：校园网/局域网内可以用这个，外网走上面那个 IPv6
            if let alt = ctl.altAddress {
                HStack(spacing: 5) {
                    Text("局域网")
                        .font(.system(size: 9.5))
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(.primary.opacity(0.06)))
                    Text(alt)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.tertiary)
                    Spacer(minLength: 0)
                }
            }

            // 谁连进来了 —— 只在真有会话时出现，无会话时不占位、不刷存在感
            if !ctl.stats.peers.isEmpty {
                Divider().opacity(0.3)
                peerRows
            }

            Divider().opacity(0.3)

            HStack(spacing: 0) {
                metric("会话", "\(ctl.stats.clients)")
                metricDivider
                metric("帧率", "\(Cfg.targetFPS)")
                metricDivider
                metric("编码", "Progressive")
            }
        }
        .padding(15)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: T.cardRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: T.cardRadius, style: .continuous)
                .strokeBorder(.white.opacity(0.10), lineWidth: 0.8)
        )
    }

    private var metricDivider: some View {
        Rectangle()
            .fill(.primary.opacity(0.08))
            .frame(width: 1, height: 22)
    }

    // MARK: 连接来源

    /// 最多列 3 条，再多就折成「还有 N 个」——
    /// 卡片高度是固定的，同时 5 个客户端连进来会把下面的指标栏挤出可视区
    private var peerRows: some View {
        let shown = Array(ctl.stats.peers.prefix(3))
        let extra = ctl.stats.peers.count - shown.count
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("连接来源")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                Spacer()
                if extra > 0 {
                    Text("还有 \(extra) 个")
                        .font(.system(size: 9.5))
                        .foregroundStyle(.tertiary)
                }
            }
            ForEach(shown) { peer in
                HStack(spacing: 6) {
                    // 一个小圆点表示在线，与顶部状态灯同一套语义
                    Circle()
                        .fill(.green.opacity(0.85))
                        .frame(width: 5, height: 5)
                    Text(peer.display)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                    scopeChip(peer.scope)
                    Spacer(minLength: 0)
                    // 端口能提示是不是 NAT 后的同一个出口，排查时有用。
                    // 必须转成 String 再拼 —— SwiftUI 的 Text("\(int)") 会走本地化
                    // 数字格式化，53604 会显示成「53,604」，端口加千分位毫无意义。
                    Text(":" + String(peer.port))
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(.tertiary)
                }
            }
        }
    }

    private func scopeChip(_ scope: Peer.Scope) -> some View {
        Text(scope.rawValue)
            .font(.system(size: 9))
            .foregroundStyle(scope == .wan ? Color.orange.opacity(0.95) : Color.secondary)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(
                Capsule().fill(
                    scope == .wan ? Color.orange.opacity(0.12) : Color.primary.opacity(0.06)
                )
            )
    }

    private func metric(_ label: String, _ value: String) -> some View {
        VStack(spacing: 3) {
            Text(value)
                .font(.system(size: 13, weight: .medium, design: .rounded))
                .foregroundStyle(.primary)
                .lineLimit(1)
                // Progressive 比纯数字长得多，统一压到小一号+缩放，避免把三栏撑歪
                .minimumScaleFactor(0.6)
            Text(label)
                .font(.system(size: 9.5))
                .foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity)
    }

    private func copyAddress() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(ctl.connectAddress, forType: .string)
        withAnimation(.smooth) { ui.copied = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
            withAnimation(.smooth) { ui.copied = false }
        }
    }

    // MARK: 日志

    /// 一条渲染用的日志
    private struct LogLine: Identifiable {
        let id: Int
        let text: String
        let level: Color
    }

    /// 过噪 → 剥前缀 → 合并连续重复
    /// （shadow 在握手阶段会把同一条 WARN 刷十几二十遍，不清洗根本没法看）
    /// 注意：级别要在剥前缀「之前」判，因为 INFO/WARN/ERROR 就在前缀里
    private var logLines: [LogLine] {
        var texts: [String] = []
        var levels: [Color] = []

        for raw in ctl.logTail {
            let body = clean(raw)
            // 噪声判定要对「剥掉前缀后的正文」做：
            // 原始行带着 `[时间][WARN][com.freerdp...] - [msg]: ` 前缀，
            // 「整行都是星号」这类判断在原始行上永远不成立
            if isNoise(body) || isNoise(raw) { continue }
            let level = tint(raw)
            if let last = texts.last,
               let (lastBody, lastCount) = splitRepeat(last),
               lastBody == body {
                texts[texts.count - 1] = "\(body)   ×\(lastCount + 1)"
                // 重复行里只要有一条是错误，整组就按错误色显示
                if level != .secondary { levels[levels.count - 1] = level }
            } else {
                texts.append(body)
                levels.append(level)
            }
        }

        return texts.enumerated().map { LogLine(id: $0.offset, text: $0.element, level: levels[$0.offset]) }
    }

    /// 拆出「正文 + 已有的 ×N 尾巴」
    private func splitRepeat(_ s: String) -> (String, Int)? {
        guard let r = s.range(of: "   ×", options: .backwards) else { return (s, 1) }
        let n = Int(s[r.upperBound...]) ?? 1
        return (String(s[..<r.lowerBound]), n)
    }

    private var logCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("运行日志")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("清空") { ctl.clearLog() }
                    .font(.system(size: 10.5))
                    .buttonStyle(.plain)
                    .foregroundStyle(.tertiary)
            }

            ScrollViewReader { proxy in
                ScrollView {
                    if logLines.isEmpty {
                        Text("暂无日志")
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .padding(.top, 60)
                    } else {
                        LazyVStack(alignment: .leading, spacing: 1.5) {
                            ForEach(logLines) { item in
                                Text(item.text)
                                    .font(.system(size: 9.5, design: .monospaced))
                                    .foregroundStyle(item.level)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .id(item.id)
                            }
                        }
                        .padding(8)
                    }
                }
                .frame(maxHeight: .infinity)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(.black.opacity(0.16))
                )
                .onChange(of: logLines.count) { _, n in
                    if n > 0 {
                        withAnimation(.linear(duration: 0.15)) {
                            proxy.scrollTo(n - 1, anchor: .bottom)
                        }
                    }
                }
            }
        }
        .padding(14)
        .frame(maxHeight: .infinity)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: T.cardRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: T.cardRadius, style: .continuous)
                .strokeBorder(.white.opacity(0.10), lineWidth: 0.8)
        )
    }

    /// 剥掉 `[13:59:01:123] [INFO][com.freerdp...] - [msg]: ` 这类冗长前缀
    private func clean(_ s: String) -> String {
        var t = s
        if let r = t.range(of: "] - ["), let end = t.range(of: "]: ", range: r.upperBound..<t.endIndex) {
            t = String(t[end.upperBound...])
        }
        return t
    }

    /// 过滤噪音：这些行不代表故障，留着只会误导
    private func isNoise(_ s: String) -> Bool {
        // error 35 = EAGAIN，非阻塞 socket 暂时无数据，是正常轮询结果
        if s.contains("system error 35") { return true }
        if s.contains("Resource temporarily unavailable") { return true }

        // FreeRDP 编译期自带的 runtime-check 横幅（整行星号 / 星号开头的说明）
        if s.contains("[runtime-check]") { return true }
        if s.contains("WITH_VERBOSE_WINPR_ASSERT") { return true }
        if s.contains("This build is using") { return true }
        let stripped = s.trimmingCharacters(in: .whitespaces)
        if !stripped.isEmpty, stripped.allSatisfy({ $0 == "*" }) { return true }

        // 握手窗口期的良性 WARN：客户端在连接完全激活前就开始发输入事件，
        // FreeRDP 直接丢弃。每次连接都会出现，属正常现象，不是故障。
        if s.contains("Input event before activation") { return true }
        if s.contains("State CONNECTION_STATE_ACTIVE (or higher) requested") { return true }
        if s.contains("unexpected server message, expected flag FINALIZE_SC") { return true }
        // 音频通道在没有录音设备时查询失败，不影响画面与键鼠
        if s.contains("WTSVirtualChannelQuery failed") { return true }
        return false
    }

    private func tint(_ s: String) -> Color {
        if s.contains("ERROR") || s.contains("failure") { return .red.opacity(0.9) }
        if s.contains("WARN") { return .orange.opacity(0.9) }
        return .secondary
    }

    // MARK: 底部

    private var footer: some View {
        VStack(spacing: 6) {
            // 自启失败要如实回报，否则开关看着是开的、实际没生效
            if let err = ctl.lastAutostartError {
                Text("开机启动设置失败：\(err)")
                    .font(.system(size: 9.5))
                    .foregroundStyle(.red.opacity(0.9))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack(spacing: 10) {
                Toggle(isOn: Binding(
                    get: { ctl.autostart },
                    set: { ctl.setAutostart($0) }
                )) {
                    Text("开机启动")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                .toggleStyle(.switch)
                .controlSize(.mini)

                Spacer()

                Button {
                    ctl.toggle()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: ctl.state.isRunning ? "stop.fill" : "play.fill")
                            .font(.system(size: 10, weight: .bold))
                        Text(ctl.state.isRunning ? "停止" : "启动")
                            .font(.system(size: 12.5, weight: .semibold))
                    }
                    .frame(minWidth: 76)
                    .padding(.vertical, 7)
                    .padding(.horizontal, 15)
                }
                .buttonStyle(.plain)
                .foregroundStyle(ctl.state.isRunning ? Color.red : Color.white)
                .background {
                    if ctl.state.isRunning {
                        Capsule().strokeBorder(.red.opacity(0.30), lineWidth: 1)
                    } else {
                        Capsule().fill(Color.accentColor)
                    }
                }
                .glassEffect(.regular.interactive(), in: .capsule)
                .disabled(ctl.state == .starting)
            }
        }
    }
}