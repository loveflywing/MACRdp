import SwiftUI
import AppKit
import Combine

// MARK: - 设计令牌

/// 窗口尺寸（main.swift 初始化窗口时也要用，因此不设为 private）
///
/// ★ 这里**故意没有**「各面板该多高」的常量。
/// 窗口高度由内容自己决定（main.swift 里 hosting.sizingOptions = .preferredContentSize，
/// AppKit 读根视图的固有高度当窗口尺寸）：
/// 之前维护 compactH / expandedH / qualityH / peersH 四个数字，
/// 只要内容稍微一变（加一行提示、换个字号）就跟实际所需高度错位，
/// 表现为「底部堆一大片空白」或「底部按钮被截掉」，反复调不准。
/// 现在只保留两个**真正描述内容**的尺寸：窗口宽度、日志滚动区高度。
enum T {
    static let cardRadius: CGFloat = 22
    static let spacing: CGFloat = 12
    /// 日志滚动区的固定高度。滚动区必须有个确定高度，不能 maxHeight: .infinity ——
    /// 自适应模式下那样会让内容高度测成无穷大、窗口被撑爆。
    static let logViewH: CGFloat = 300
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
    /// 码率/帧率设置面板是否展开。与日志面板互斥 —— 两者都占竖向空间，
    /// 同时展开会把窗口撑得比屏幕还高。
    @Published var showQuality: Bool = false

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
        content
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 16)
            // 宽度固定、高度不限：根视图因此有**确定的固有尺寸**。
            // NSHostingController 的 .preferredContentSize 就是读这个固有尺寸
            // 反推窗口该多大 —— 内容多高，窗口就多高，一个常量都不用猜。
            .frame(width: T.width)
            // ★ 这里**不能** ignoreSafeArea(.top)。
            //   .fullSizeContentView 下 contentView 本来就含标题栏区域，
            //   再让根视图忽略安全区，那 32pt 标题栏会被算两遍：
            //   实测「停止」按钮下方多出 57pt 空白（含正常 16pt 边距，即多算 32pt）。
            //   现在内容留在安全区内（自动避开红绿灯），安全区外的标题栏区域
            //   只由背景去铺 —— 见下一行。
            // 背景要铺满整个窗口（含标题栏），所以单独让它 ignoreSafeArea。
            // background 只填充、不参与尺寸计算，不会撑高窗口。
            .background { backdrop.ignoresSafeArea() }
            .animation(.smooth(duration: 0.3), value: ui.showLog)
            .animation(.smooth(duration: 0.3), value: ui.showQuality)
            .animation(.smooth(duration: 0.3), value: ctl.state)
    }

    /// 内容主体。
    ///
    /// ★ 这里**故意不加** `.frame(maxHeight: .infinity)`。
    /// 那个修饰器会让视图「可无限伸展」，从而失去固有高度：
    ///   · NSWindow(contentViewController:) 拿不到确定尺寸 → 套默认大值（实测 965pt）
    ///   · 内容在这个过高空间里垂直居中 → 上下各一大片空白
    /// 去掉之后内容按自身的固有高度布局，配合 main.swift 里
    /// `hosting.sizingOptions = .preferredContentSize`，
    /// 窗口高度会自动跟着内容走 —— 不需要任何硬编码常量，
    /// 也不需要手动测量+通知，加一行文字窗口自己就长高。
    private var content: some View {
        VStack(spacing: T.spacing) {
            header
            heroCard
            // 日志与画质设置互斥：都占竖向空间，叠起来窗口会超出屏幕
            if ui.showLog {
                logCard.transition(.opacity.combined(with: .move(edge: .bottom)))
            } else if ui.showQuality {
                qualityCard.transition(.opacity.combined(with: .move(edge: .top)))
            }
            footer
        }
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

            // 画质设置：点一下展开码率/帧率档位
            Button {
                withAnimation(.smooth) {
                    ui.showQuality.toggle()
                    if ui.showQuality { ui.showLog = false }
                }
            } label: {
                Image(systemName: ui.showQuality ? "chevron.down" : "slider.horizontal.3")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(ui.showQuality ? Color.accentColor : Color.secondary)
                    .frame(width: 24, height: 24)
                    .contentTransition(.symbolEffect(.replace))
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: .circle)
            .help(ui.showQuality ? "收起画质设置" : "码率与帧率")

            Button {
                withAnimation(.smooth) {
                    ui.showLog.toggle()
                    if ui.showLog { ui.showQuality = false }
                }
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

    // MARK: 画质设置（码率 / 帧率）

    /// 一排胶囊按钮，点哪个就生效哪个。
    /// 选中项用强调色填充，未选中是半透明灰 —— 一眼能看出当前档位。
    private func choiceRow(
        title: String,
        subtitle: String,
        choices: [Int],
        current: Int,
        unit: String,
        format: @escaping (Int) -> String,
        action: @escaping (Int) -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Text(title)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(subtitle)
                    .font(.system(size: 9.5))
                    .foregroundStyle(.tertiary)
            }

            HStack(spacing: 6) {
                ForEach(choices, id: \.self) { value in
                    let selected = (value == current)
                    Button {
                        action(value)
                    } label: {
                        Text(format(value))
                            .font(.system(size: 11, weight: selected ? .semibold : .regular,
                                          design: .rounded))
                            .foregroundStyle(selected ? Color.white : Color.secondary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                            .background {
                                if selected {
                                    Capsule().fill(Color.accentColor)
                                } else {
                                    Capsule().fill(.primary.opacity(0.06))
                                }
                            }
                    }
                    .buttonStyle(.plain)
                    .help("\(format(value))\(unit)")
                }
            }
        }
    }

    private var qualityCard: some View {
        let bitrateNow = Int(ctl.bitrateText) ?? 80000
        let fpsNow = Int(ctl.fpsText) ?? 60
        return VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("画质与延迟")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                Spacer()
                // 说明「改动会重启」，避免用户点完看到状态闪一下以为出故障
                if ctl.state.isRunning {
                    Text("切换会重启服务，约 1 秒")
                        .font(.system(size: 9))
                        .foregroundStyle(.tertiary)
                }
            }

            choiceRow(
                title: "码率",
                subtitle: "越高越清晰，越吃带宽",
                choices: Cfg.bitrateChoices,
                current: bitrateNow,
                unit: " Mbps",
                format: { "\($0 / 1000)M" },
                action: { ctl.setBitrate($0) }
            )

            choiceRow(
                title: "帧率",
                subtitle: "越高越流畅，越吃编码",
                choices: Cfg.fpsChoices,
                current: fpsNow,
                unit: " fps",
                format: { "\($0)" },
                action: { ctl.setFPS($0) }
            )

            // 给一句场景建议 —— 这组参数是实测调出来的，直接告诉用户怎么选
            Text(hint(bitrate: bitrateNow, fps: fpsNow))
                .font(.system(size: 9.5))
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        // 不写 maxHeight: .infinity —— 那是日志面板的做法（它要占满剩余空间给滚动区）。
        // 画质面板高度由内容决定，写 infinity 会把卡片拉出一大片空白。
        .frame(maxWidth: .infinity, alignment: .top)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: T.cardRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: T.cardRadius, style: .continuous)
                .strokeBorder(.white.opacity(0.10), lineWidth: 0.8)
        )
    }

    /// 按当前档位给一句人话建议
    private func hint(bitrate: Int, fps: Int) -> String {
        var parts: [String] = []
        if bitrate <= 12000 {
            parts.append("低码率：适合公网/长肥管道，延迟最低，静态画面仍清晰")
        } else if bitrate <= 40000 {
            parts.append("中码率：局域网推荐，动态画面更细腻")
        } else {
            parts.append("高码率：4K 高动态才需要，公网高延迟下容易积压")
        }
        if fps <= 30 {
            parts.append("低帧率：编码压力小、延迟低，但光标刷新偏慢")
        } else {
            parts.append("高帧率：鼠标更跟手，代价是编码占用翻倍")
        }
        return parts.joined(separator: "；") + "。"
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
                // 日志滚动区固定高度（不是 maxHeight: .infinity）。
                // 窗口现在是「内容多高就多高」的自适应模式，
                // 留 maxHeight: .infinity 会让 ScrollView 无限伸展 →
                // 内容高度测成无穷大 → 窗口被撑爆。
                .frame(height: T.logViewH)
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