import AppKit
import SwiftUI
import Combine
import ServiceManagement

// MARK: - 配置

enum Cfg {
    static let port = ProcessInfo.processInfo.environment["PORT"] ?? "3389"

    // MARK: 码率 / 帧率（可运行时调整，持久化到 UserDefaults）
    //
    // 为什么不再用 `let` + 环境变量：
    //   原来这两个值是纯环境变量，改一次必须重启进程、而且没法在界面上切。
    //   用户实测发现 12 Mbps/30fps 与 40 Mbps/60fps 适合不同场景（局域网要画质、
    //   公网长肥管道要低延迟），需要随手切换，所以改成可写状态。
    //
    // 优先级：环境变量 > UserDefaults > 默认值。
    //   环境变量仍然优先，是为了保留命令行调试能力（run-shadow.sh / 临时覆盖）。

    private static let kBitrate = "MacRDP.bitrate"
    private static let kFPS = "MacRDP.fps"

    /// 码率（kbit/s）。允许的档位见 `bitrateChoices`。
    static var bitrate: String {
        get {
            if let e = ProcessInfo.processInfo.environment["BITRATE"] { return e }
            let v = UserDefaults.standard.integer(forKey: kBitrate)
            return v > 0 ? String(v) : "80000"
        }
        set { UserDefaults.standard.set(Int(newValue) ?? 80000, forKey: kBitrate) }
    }

    /// 采集帧率：ScreenCaptureKit 向系统索取的帧率（mac_shadow_fps 读此环境变量）。
    /// 库里的合法区间是 1~70，越界会打日志并回落 30。
    static var targetFPS: String {
        get {
            if let e = ProcessInfo.processInfo.environment["FREERDP_SHADOW_FPS"] { return e }
            let v = UserDefaults.standard.integer(forKey: kFPS)
            return v > 0 ? String(v) : "60"
        }
        set { UserDefaults.standard.set(Int(newValue) ?? 60, forKey: kFPS) }
    }

    /// 界面上的档位。选这几个值是有依据的，不是凑数：
    ///   码率：12 是实测「静态只吃 3.8 Mbps」时仍不糊的下限；20/40 适合局域网；
    ///         80 是原默认值（4K 高动态才需要）。
    ///   帧率：30 让编码次数减半、延迟明显下降；60 是流畅度上限；
    ///         45 是两个极端之间的折中。
    static let bitrateChoices: [Int] = [8000, 12000, 20000, 40000, 80000]
    static let fpsChoices: [Int] = [15, 24, 30, 45, 60]

    /// 在途帧数跟着帧率走：帧率高时管道要有足够帧才喂得饱，
    /// 帧率低时少放几帧能进一步压低端到端延迟。
    static func framesInFlight(forFPS fps: Int) -> String {
        if fps >= 55 { return "6" }
        if fps >= 40 { return "5" }
        if fps >= 25 { return "4" }
        return "3"
    }

    /// FreeRDP 根目录。查找顺序（前者优先）：
    ///   1. 环境变量 FREERDP_PREFIX（调试时覆盖用）
    ///   2. **App 包内嵌**：Contents/Resources/freerdp —— 自包含分发包走这条
    ///   3. ~/Applications/freerdp —— 本机开发环境的安装位置
    ///
    /// 为什么必须先查包内：打包给别人时对方机器没有 ~/Applications/freerdp，
    /// 只认开发路径的话 App 换个机器就罢工。
    static var freerdpPrefix: String {
        if let p = ProcessInfo.processInfo.environment["FREERDP_PREFIX"] { return p }

        if let res = Bundle.main.resourceURL?.path {
            let embedded = res + "/freerdp"
            if FileManager.default.fileExists(atPath: embedded + "/bin/freerdp-shadow-cli") {
                return embedded
            }
        }
        return NSHomeDirectory() + "/Applications/freerdp"
    }

    /// 内嵌版标记：包内自带 FreeRDP 时为 true。
    /// dylib 靠 @rpath 找同级目录，不需要 DYLD_LIBRARY_PATH；
    /// 外置版必须靠 DYLD_LIBRARY_PATH 指到 lib，两种环境变量需求不同。
    static var isEmbedded: Bool {
        guard let res = Bundle.main.resourceURL?.path else { return false }
        return freerdpPrefix.hasPrefix(res + "/freerdp")
    }

    static var shadowBin: String { freerdpPrefix + "/bin/freerdp-shadow-cli" }

    /// 项目根目录（仅开发环境有意义）。
    ///
    /// 历史写法是「从可执行文件上溯 5 层」，因为它假定布局是
    /// `<root>/app/MacRDP.app/Contents/MacOS/MacRDP`。
    /// 这个假定在分发包里会崩：
    ///   装到 /Applications/MacRDP.app 后上溯 5 层 = **"/" 磁盘根**，
    ///   于是去 /sam/SAM 找凭据（永远找不到，反倒"正确"地退化成 PAM）；
    ///   更糟的是日志和排查会显示一个荒诞的路径，误导判断。
    ///
    /// 改为从 bundle 往回走、并**校验结果里确实有 app/MacRDP.app**，
    /// 不像开发布局就返回 nil，让调用方走兜底路径。
    static var projectRoot: String? {
        guard let bundle = Bundle.main.bundleURL.resolvingSymlinksInPath() as URL? else {
            return nil
        }
        // bundle = <root>/app/MacRDP.app → 上溯 2 层 = <root>
        let candidate = bundle
            .deletingLastPathComponent()   // <root>/app
            .deletingLastPathComponent()   // <root>
            .path
        // 校验：真正的项目根下必须有 app/MacRDP.app 这个结构
        let marker = candidate + "/app/MacRDP.app"
        if FileManager.default.fileExists(atPath: marker) { return candidate }
        return nil
    }

    /// SAM 凭据文件。**不存在是合法状态** —— 没有 SAM 时自动改走 PAM。
    ///
    /// 查找顺序：
    ///   1. 环境变量 SAM_FILE（调试覆盖）
    ///   2. 开发布局的 <root>/sam/SAM
    ///   3. **分发版**：~/Library/Application Support/MacRDP/sam/SAM
    ///
    /// 第 3 条是为分发包准备的：装到 /Applications 后没有"项目根"，
    /// 但用户仍可能想自己放一份 SAM 用 NLA。放在 Application Support 下
    /// 既符合 macOS 规范，也不受 App 位置变化影响。
    static var samFile: String {
        if let p = ProcessInfo.processInfo.environment["SAM_FILE"] { return p }
        if let root = projectRoot { return root + "/sam/SAM" }
        return supportDir + "/sam/SAM"
    }

    /// 分发版的可写数据目录：~/Library/Application Support/MacRDP
    static var supportDir: String {
        let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                            in: .userDomainMask).first?.path
            ?? (NSHomeDirectory() + "/Library/Application Support")
        return base + "/MacRDP"
    }

    static var logFile: String { NSHomeDirectory() + "/Library/Logs/MacRDP.log" }
}

// MARK: - 服务状态

enum ServerState: Equatable {
    case stopped
    case starting
    case running
    case failed(String)

    var title: String {
        switch self {
        case .stopped: return "已停止"
        case .starting: return "启动中"
        case .running: return "运行中"
        case .failed: return "异常"
        }
    }

    var isRunning: Bool {
        if case .running = self { return true }
        return false
    }
}

/// 一个已建立的 RDP 连接的对端。
///
/// 数据来自 `lsof -iTCP:3389 -sTCP:ESTABLISHED` 的 `->` 右半边，
/// 不是从 FreeRDP 日志里猜的 —— shadow 的日志里没有稳定的对端地址行。
struct Peer: Equatable, Identifiable {
    /// 原始地址形态：IPv4 如 `10.0.0.5`，IPv6 带方括号如 `[2001:db8::1]`
    let address: String
    /// 对端临时端口
    let port: Int

    /// 去重键：按地址（不含端口），同一 NAT 出口的多条连接算一个来源
    var id: String { address }

    /// 界面/提示用：IPv6 去掉方括号，否则一行里两对括号很吵。
    /// IPv4-mapped 形态（`::ffff:10.0.0.5`）再剥一层，直接显示成 IPv4 ——
    /// 双栈 socket 下同一个客户端可能报这两种写法，显示成一样才不会看着像两台机器。
    var display: String {
        var s = address
        if s.hasPrefix("["), s.hasSuffix("]") {
            s = String(s.dropFirst().dropLast())
        }
        // 只剥点分十进制那种映射（`::ffff:7f00:1` 这类十六进制压缩形态保持原样）
        if s.lowercased().hasPrefix("::ffff:"), s.contains(".") {
            s = String(s.dropFirst("::ffff:".count))
        }
        return s
    }

    /// 界面提示用：`1.2.3.4` 或 `2001:db8::1`（不带端口）
    var label: String { display }

    enum Scope: String {
        case local = "本机"
        case lan = "局域网"
        case wan = "公网"
    }

    /// 粗判来源网段。不查 GeoIP、不联网 —— 只为在界面上给个一眼可辨的标签，
    /// 所以只要能区分「本机 / 内网 / 外网」三档就够。
    var scope: Scope {
        // display 已经把 IPv4-mapped 前缀剥掉了，这里直接按剥离后的形态判断
        let a = display.lowercased()

        if a == "::1" || a == "localhost" || a.hasPrefix("127.") { return .local }
        if a.hasPrefix("169.254.") { return .lan }      // IPv4 链路本地
        if a.hasPrefix("fe80:") { return .lan }         // IPv6 链路本地
        if a.hasPrefix("10.") || a.hasPrefix("192.168.") { return .lan }

        let v4 = a.split(separator: ".")
        if v4.count == 4 {
            if let second = Int(v4[1]) {
                if a.hasPrefix("172."), (16...31).contains(second) { return .lan }
                // 100.64.0.0/10 —— 运营商级 NAT（校园网/运营商大内网常见）
                if a.hasPrefix("100."), (64...127).contains(second) { return .lan }
            }
            return .wan
        }

        // IPv6 ULA fc00::/7。放在 IPv4 判定之后，避免把 IPv4 误判
        if a.hasPrefix("fc") || a.hasPrefix("fd") { return .lan }

        return .wan
    }
}

/// 从日志里解析出的运行时信息
struct Stats: Equatable {
    var clients: Int = 0
    var peers: [Peer] = []
    var lastEvent: String = ""
}

// MARK: - 服务管理器

@MainActor
final class ServerController: ObservableObject {
    @Published var state: ServerState = .stopped
    @Published var stats = Stats()
    @Published var logTail: [String] = []
    @Published var autostart: Bool = false
    /// 自启设置失败时的原因（比如被系统策略拒绝），界面上要如实告诉用户
    @Published var lastAutostartError: String?
    /// 主地址（跨公网优先 IPv6）
    @Published var localIP: String = "—"
    /// 备用地址（通常是校园网/局域网 IPv4），为空则不显示
    @Published var altIP: String = ""

    private var process: Process?
    private var logHandle: FileHandle?
    private var logTimer: Timer?
    private var healthTimer: Timer?
    private var ipTimer: Timer?
    /// 用户点了「清空」后暂停从文件回填
    private var logSuppressed = false

    init() {
        refreshAutostart()
        refreshIP()
        // 启动时若已在运行（比如 App 重启），接管状态
        if isPortListening() {
            state = .running
        }
        startIPTimer()
        observeWake()
    }

    // MARK: 端口探测

    func isPortListening() -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        p.arguments = ["-nP", "-iTCP:\(Cfg.port)", "-sTCP:LISTEN"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return false }
        p.waitUntilExit()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        return !data.isEmpty
    }

    // MARK: 启停

    func start() {
        guard process == nil else { return }
        guard FileManager.default.fileExists(atPath: Cfg.shadowBin) else {
            state = .failed("找不到 shadow 服务端，请先编译 FreeRDP")
            return
        }
        // SAM 不再是硬性依赖：缺 SAM 时自动改走 PAM（用本机登录密码验证）。
        // 自包含分发包里故意不带 SAM —— 那文件存的是密码哈希，不能随包外发。
        let hasSAM = FileManager.default.fileExists(atPath: Cfg.samFile)
        if isPortListening() {
            state = .running
            startTimers()
            return
        }

        state = .starting
        let p = Process()
        p.executableURL = URL(fileURLWithPath: Cfg.shadowBin)

        // 清掉上一次会话的日志残留，避免把旧的失败记录当成本次故障
        logTail.removeAll()
        try? FileManager.default.removeItem(atPath: Cfg.logFile)

        var env = ProcessInfo.processInfo.environment
        // 内嵌版靠 @rpath 找同级 lib，不需要（也不该依赖）环境变量；
        // 外置版必须用 DYLD_LIBRARY_PATH 指到 lib 目录才能加载 6 个 dylib。
        // 两种都设上也无害：内嵌版指向自己包内的 lib，正好一致。
        env["DYLD_LIBRARY_PATH"] = Cfg.freerdpPrefix + "/lib"
        // 帧率与在途帧：progressive 编码下 6 帧能喂饱管道（实测 1→5）。
        // 值随用户选的帧率走 —— 低帧率时留那么多在途帧只会平添延迟。
        let fpsInt = Int(Cfg.targetFPS) ?? 60;
        env["FREERDP_SHADOW_FPS"] = Cfg.targetFPS;
        env["FREERDP_SHADOW_GFX_FRAMES_IN_FLIGHT"] = Cfg.framesInFlight(forFPS: fpsInt);
        // ★ 名字必须是 FREERDP_SHADOW_MAC_RESIZE，不是 FREERDP_SHADOW_RESIZE。
        //   mac_shadow.c 里写死的是：
        //     #define MAC_SHADOW_RESIZE_ENV "FREERDP_SHADOW_MAC_RESIZE"
        //   少一个 _MAC 就完全不生效，而且不会报错 —— 表现为「客户端分辨率变了，
        //   但画面还是 Mac 原始分辨率，周围一圈黑边」。这个坑踩了很久才找到。
        //   开启后：客户端连上来，Mac 显示器短暂切到客户端的分辨率（物理屏幕会黑一下），
        //   最后一个客户端断开后自动切回原来的模式。
        env["FREERDP_SHADOW_MAC_RESIZE"] = env["FREERDP_SHADOW_MAC_RESIZE"] ?? "1"
        p.environment = env

        // 认证方式二选一，由「有没有 SAM 文件」决定：
        //
        //   /sec:nla + /sam-file  →  NTLM 校验 SAM 里的哈希。本机开发环境用这条，
        //                            客户端弹框体验最接近 Windows 域环境。
        //   /sec:tls              →  走 PAM（macOS checkpw），校验的是**本机登录密码**。
        //                            分发给别人时用这条 —— 不需要任何凭据文件。
        //
        // 为什么不能两个都要：看 shadow_client.c 的判断，PAM 回调只在
        // `!(NlaSecurity || ExtSecurity)` 时才被调用 —— 开了 NLA 就永远走 SAM，
        // PAM 形同不存在。帮助文本说「-sec-nla 才走 PAM」是**反的**，别信。
        var authArgs: [String]
        if hasSAM {
            authArgs = ["/sec:nla", "/sam-file:\(Cfg.samFile)"]
        } else {
            // 显式给个不存在的 sam-file 也没用，直接切 TLS 走 PAM
            authArgs = ["/sec:tls"]
        }

        // H.264 走 Apple VideoToolbox 硬件编码（编译期 WITH_APPLE_VIDEOTOOLBOX=ON
        // 且 WITH_GFX_H264=ON，已确认在 buildflags.h 里）。
        //
        // ★★ 只开 AVC420，必须继续关掉 AVC444 —— 这是 v2.9 的关键。
        //
        // v2.8 曾把 `-gfx-avc420 -gfx-avc444` 两条一起删掉，结果画面发紫 + 乱色块。
        // 排查结论（实测日志 + 源码对齐）：
        //
        //  ① `-gfx-avc444` 的默认值也是 BoolValueTrue（shadow.c:140），删掉它等于
        //     把 AVC444 打开了。而 AVC444 的优先级**高于** AVC420：
        //     shadow_client.c:2099 先判 `GfxAVC444 || GfxAVC444v2`，命中就走
        //     shadow_client_send_avc444()，根本轮不到 AVC420。
        //
        //  ② `avc444v2 = avc444`（shadow_client.c:1043），且 AVC444v2 **没有独立的
        //     命令行开关**，所以关掉 `-gfx-avc444` 是关掉 v2 的唯一途径。
        //
        //  ③ AVC444 把一帧拆成两条 H.264 流分别编码（h264.c:665 编 luma、
        //     h264.c:680 编 chroma），VideoToolbox 要为每条流各跑一次同步的
        //     VTCompressionSessionCompleteFrames。实测 avg cost 从 11.15ms
        //     直接翻到 24ms，帧率从 50fps 掉到 39fps —— 等于白折腾。
        //
        //  ④ 更致命的是颜色：AVC444v2 的色度辅助视图按整帧宽度铺排
        //     （yuv.c:942 起），而 shadow 只编「变化区域」。FreeRDP 自己在
        //     yuv.c:947 的注释里就写了这种情况的后果 ——
        //     "the client showed smeared, blocky colours"，与实测现象一字不差。
        //
        // 所以：AVC420 开、AVC444 关。AVC420 是 4:2:0 + 单条流，VT 硬编一次搞定，
        // 也是原先设计要走的路径。
        //
        // 出问题（黑屏/花屏）时用 MACRDP_NO_AVC=1 一键全退回 progressive。
        var codecArgs = [
            "+gfx",
            "-gfx-planar",
            "-gfx-rfx",
            "-nsc",
            "-gfx-avc444",
            "+gfx-progressive",
            "/codec:h264:rate-control:vbr,h264:bitrate:\(Cfg.bitrate)"
        ]
        if ProcessInfo.processInfo.environment["MACRDP_NO_AVC"] == "1" {
            codecArgs.insert("-gfx-avc420", at: 5)
        }
        p.arguments = [
            "/port:\(Cfg.port)",
            "/bind-address:[::],0.0.0.0",
            "+auth"
        ] + authArgs + codecArgs + [
            "/may-view",
            "/may-interact",
            "/log-level:INFO"
        ]

        // 不用 Pipe 接 stdout：freerdp-shadow-cli 的 stdout 接到管道时是「块缓冲」的，
// 日志会攒够 4KB 才 flush，GUI 侧一行都收不到。
// 让它直接写文件（等于 shell 的 >> 重定向，这条路径实测有输出），
// GUI 再定时读文件 —— 与 run-shadow.sh 的做法一致，可靠。
        FileManager.default.createFile(atPath: Cfg.logFile, contents: nil)
        guard let logHandle = FileHandle(forWritingAtPath: Cfg.logFile) else {
            state = .failed("无法写入日志文件")
            return
        }
        try? logHandle.seekToEnd()
        p.standardOutput = logHandle
        p.standardError = logHandle
        self.logHandle = logHandle

        p.terminationHandler = { [weak self] proc in
            Task { @MainActor in
                guard let self else { return }
                self.process = nil
                try? self.logHandle?.close()
                self.logHandle = nil
                self.stopTimers()
                if !self.isPortListening() {
                    self.state = .stopped
                }
            }
        }

        do {
            try p.run()
            self.process = p
            writeBanner("启动 shadow server（端口 \(Cfg.port)）")
            // 把生效的画质参数写进日志：出问题时第一件事就是确认「到底跑在哪档」
            writeBanner("画质：\((Int(Cfg.bitrate) ?? 80000) / 1000) Mbps / \(Cfg.targetFPS) fps")
            // 编码器：AVC(硬件 VideoToolbox) 与 progressive 的取舍，
            // 是帧率与兼容性的关键开关，必须能从日志一眼确认
            writeBanner(ProcessInfo.processInfo.environment["MACRDP_NO_AVC"] == "1"
                ? "编码：progressive（MACRDP_NO_AVC=1，已禁用 H.264 硬编）"
                : "编码：H.264 AVC420（Apple VideoToolbox 硬件编码，AVC444 已关闭）")
            writeBanner(hasSAM
                ? "认证方式：NLA（校验 sam/SAM 中的凭据）"
                : "认证方式：PAM（校验本机登录用户名与密码）")
            if Cfg.isEmbedded {
                writeBanner("FreeRDP：App 内置（\(Cfg.freerdpPrefix)）")
            } else {
                writeBanner("FreeRDP：外部安装（\(Cfg.freerdpPrefix)）")
            }
            // 把 SAM 判定也写清楚：分发包里看不到 sam/SAM 时，
            // 用户会怀疑「是不是缺文件」——明确告诉他这是设计如此
            if !hasSAM {
                writeBanner("未找到 sam/SAM（位置 \(Cfg.samFile)），已自动改用 PAM")
            }
            startTimers()
            // 1.5 秒后确认是否真的在监听
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                Task { @MainActor in
                    guard let self else { return }
                    if self.isPortListening() {
                        self.state = .running
                    } else if case .starting = self.state {
                        self.state = .failed("服务未能监听端口，请查看日志")
                    }
                }
            }
        } catch {
            state = .failed(error.localizedDescription)
            self.process = nil
        }
    }

    /// 往日志追加一行我们自己的标记（时间格式与 FreeRDP 一致，便于混排）
    private func writeBanner(_ msg: String) {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        let line = "[\(f.string(from: Date()))] [INFO][macrdp] - [ui]: \(msg)\n"
        guard let d = line.data(using: .utf8) else { return }
        if let h = logHandle {
            try? h.seekToEnd()
            h.write(d)
        } else {
            // 进程还没启动时就写 banner（比如 init 里报告自启状态）—— 日志文件尚不存在。
            // FileHandle(forWritingAtPath:) 要求文件已存在，不存在会返回 nil 且静默丢消息，
            // 所以先用 createFile 兜一层（已存在则不动内容）。
            if !FileManager.default.fileExists(atPath: Cfg.logFile) {
                FileManager.default.createFile(atPath: Cfg.logFile, contents: nil)
            }
            if let h = FileHandle(forWritingAtPath: Cfg.logFile) {
                h.seekToEndOfFile()
                h.write(d)
                try? h.close()
            }
        }
    }

    func stop() {
        stopTimers()
        if let p = process, p.isRunning {
            p.terminate()
        }
        try? logHandle?.close()
        logHandle = nil
        process = nil
        // 兜底：只清理占用本端口的那个实例。
        // 不能用 `pkill -f freerdp-shadow-cli` —— 那会把用户别的实例一起杀掉
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                if self.isPortListening() {
                    self.killPortOwner()
                }
                self.state = .stopped
                self.stats = Stats()
                self.lastClientCount = 0
            }
        }
    }

    /// 杀掉占用本端口的进程（精确，不误伤其他实例）
    private func killPortOwner() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        p.arguments = ["-nP", "-iTCP:\(Cfg.port)", "-sTCP:LISTEN", "-t"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return }
        p.waitUntilExit()
        let text = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        for pidStr in text.split(separator: "\n") {
            if let pid = Int32(pidStr.trimmingCharacters(in: .whitespaces)) {
                kill(pid, SIGTERM)
            }
        }
    }

    func toggle() {
        if state.isRunning || process != nil { stop() } else { start() }
    }

    // MARK: 码率 / 帧率热切换

    /// 当前码率（kbit/s），界面直接绑它
    var bitrateText: String { Cfg.bitrate }

    /// 当前帧率
    var fpsText: String { Cfg.targetFPS }

    /// 改码率。**只有服务在跑才需要重启**——`/codec:...bitrate:` 是启动参数，
    /// FreeRDP 没有运行时改码率的接口。重启只要 1 秒左右，客户端会自动重连。
    func setBitrate(_ kbps: Int) {
        guard String(kbps) != Cfg.bitrate else { return }
        Cfg.bitrate = String(kbps)
        restartIfRunning(reason: "码率切换为 \(kbps / 1000) Mbps")
    }

    /// 改帧率。同理需要重启，因为 FREERDP_SHADOW_FPS 是进程启动时读的环境变量。
    func setFPS(_ fps: Int) {
        guard String(fps) != Cfg.targetFPS else { return }
        Cfg.targetFPS = String(fps)
        restartIfRunning(reason: "帧率切换为 \(fps) fps")
    }

    /// 服务在跑就重启生效，没跑就只存下配置（下次启动用新值）
    private func restartIfRunning(reason: String) {
        objectWillChange.send()
        guard state.isRunning || process != nil else {
            writeBanner("\(reason)（服务未运行，已保存，下次启动生效）")
            return
        }
        writeBanner("\(reason)，正在重启服务…")
        stop()
        // 等 stop() 的兜底清理（1.2 秒后确认端口已释放）跑完再启动，
        // 否则会撞上「端口还被占着」→ start() 直接判 running 却不真正重启。
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.start()
            }
        }
    }

    /// App 将要退出时的清理：必须同步做完，不能走 stop() 里的延迟回调
    /// （那时进程已经退出了，回调根本不会执行，会留下孤儿进程占着 3389 端口）
    func shutdown() {
        stopTimers()
        if let p = process, p.isRunning {
            p.terminate()
            // 给它 0.6 秒优雅退出，超时再补一刀
            let deadline = Date().addingTimeInterval(0.6)
            while p.isRunning && Date() < deadline {
                usleep(50_000)
            }
            if p.isRunning { kill(p.processIdentifier, SIGKILL) }
        }
        try? logHandle?.close()
        logHandle = nil
        process = nil
    }

    // MARK: 定时刷新

    private func startTimers() {
        logTimer?.invalidate()
        logTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.reloadLog() }
        }
        healthTimer?.invalidate()
        healthTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.checkHealth() }
        }
        reloadLog()
    }

    private func stopTimers() {
        logTimer?.invalidate(); logTimer = nil
        healthTimer?.invalidate(); healthTimer = nil
    }

    private func checkHealth() {
        let listening = isPortListening()
        if listening, case .starting = state { state = .running }
        if listening, case .stopped = state { state = .running }
        if !listening, case .running = state { state = .stopped }

        // 会话数与对端 IP 都从 lsof 拿 —— shadow 的日志里没有可靠的
        // 「客户端已连接」标志，也没有稳定的对端地址行，靠正则猜会永远显示 0
        let peers = establishedPeers()
        if peers.count != stats.clients || peers != stats.peers {
            var s = stats
            s.clients = peers.count
            s.peers = peers
            stats = s
        }
        noteClientChange(peers)
    }

    /// 统计连到本端口的已建立连接，并保留对端地址。
    /// 不能按 PID 数：同一个进程在双栈下会占两条连接（IPv4/IPv6 各一），
    /// 会把 1 个客户端算成 2 个。按「对端地址」去重才是真实会话数。
    ///
    /// 会话数和 IP 从同一次 lsof 输出里一起取，不额外 spawn 进程 ——
    /// 这个函数 3 秒跑一次，多开一次 lsof 就要多扫一遍内核 fd 表。
    private func establishedPeers() -> [Peer] {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        p.arguments = ["-nP", "-iTCP:\(Cfg.port)", "-sTCP:ESTABLISHED"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return [] }
        p.waitUntilExit()
        let text = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""

        // 只解析 `->对端` 里的对端地址，去掉端口后去重
        var seen = Set<String>()
        var peers: [Peer] = []
        for line in text.split(separator: "\n") {
            guard let r = line.range(of: "->") else { continue }
            var peer = String(line[r.upperBound...])
            // 去掉尾部的 (ESTABLISHED)
            if let space = peer.firstIndex(of: " ") { peer = String(peer[..<space]) }
            // 去掉尾部的 (ESTABLISHED) 变体：(ESTABLISHED)
            // IPv6 形如 [::1].54321，IPv4 形如 127.0.0.1:54321
            var addr = peer
            var port = 0
            if addr.hasPrefix("[") {
                guard let close = addr.firstIndex(of: "]") else { continue }
                let rest = addr[addr.index(after: close)...]
                // 形如 `].54321` 或 `]:54321`
                let portStr = rest.drop { $0 == "." || $0 == ":" }
                port = Int(portStr) ?? 0
                addr = String(addr[addr.startIndex...close])
            } else if let colon = addr.lastIndex(of: ":") {
                port = Int(addr[addr.index(after: colon)...]) ?? 0
                addr = String(addr[..<colon])
            }
            guard !addr.isEmpty else { continue }
            // 同一对端地址多条连接只算一个会话（双栈下 1 个客户端 = 2 条连接）
            if seen.insert(addr).inserted {
                peers.append(Peer(address: addr, port: port))
            }
        }
        return peers
    }

    // MARK: 日志

    /// 客户端连上/断开时往日志里写一条人话，避免日志被过滤后一片空白
    private var lastClientCount = 0
    /// 防止 noteClientChange → reloadLog → noteClientChange 递归
    private var inNote = false

    private func noteClientChange(_ peers: [Peer]) {
        let n = peers.count
        guard n != lastClientCount, !inNote else { return }
        let was = lastClientCount
        lastClientCount = n
        inNote = true
        defer { inNote = false }

        if n > was {
            let who = peers.map(\.label).joined(separator: "、")
            writeBanner("客户端已连接：\(who)（当前 \(n) 个会话）")
        } else if n == 0 {
            writeBanner("客户端已断开，等待新连接")
        } else {
            let who = peers.map(\.label).joined(separator: "、")
            writeBanner("会话变化：\(was) → \(n)（\(who)）")
        }
        reloadLog()
    }

    func reloadLog() {
        // suppressed 期间不再从文件回填，否则「清空」后 2 秒又被刷回来
        guard !logSuppressed else { return }
        guard let content = try? String(contentsOfFile: Cfg.logFile, encoding: .utf8) else { return }
        let lines = content.split(separator: "\n", omittingEmptySubsequences: true)
            .suffix(300).map(String.init)
        if lines != logTail { logTail = lines }
        digest(lines.map { $0 })

        // 断开事件不会让 lsof 立刻变化（socket 可能还 TIME_WAIT），
        // 靠日志里的 LOGOFF/断开标记主动复查一次会话数，才能及时提示
        if let last = lines.last,
           last.contains("LOGOFF_BY_USER")
            || last.contains("Failed to check FreeRDP file descriptor")
            || last.contains("disconnect provider ultimatum") {
            let peers = establishedPeers()
            if peers.count != stats.clients || peers != stats.peers {
                var s = stats
                s.clients = peers.count
                s.peers = peers
                stats = s
            }
            noteClientChange(peers)
        }
    }

    /// 清空日志面板（只清视图，不动磁盘日志）
    func clearLog() {
        logTail.removeAll()
        logSuppressed = true
        // 30 秒后恢复追读，避免用户清空后永远看不到新日志
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in
            Task { @MainActor in self?.logSuppressed = false }
        }
    }

    /// 从日志里提取有意义的运行指标
    private func digest(_ lines: [String]) {
        var s = stats
        for line in lines {
            if line.contains("authentication failure") || line.contains("SEC_E_LOGON_FAILURE") {
                s.lastEvent = "认证失败"
            }
        }
        if s != stats { stats = s }
    }

    // MARK: 开机自启

    /// 用 SMAppService（macOS 13+ 官方方案）而不是手写 LaunchAgent plist。
    /// 手写 plist 只把文件落到 ~/Library/LaunchAgents 并不会被 launchd 加载，
    /// 于是界面会显示「已开启」但开机根本不自启 —— 状态是假的。
    /// SMAppService 的 status 直接来自系统，开关状态永远和真实情况一致。
    private var loginItem: SMAppService { SMAppService.mainApp }

    func refreshAutostart() {
        autostart = (loginItem.status == .enabled)
        lastAutostartError = nil
    }

    /// 把 SMAppService 的原始状态写进日志。
    /// 不能放在 init/refreshAutostart 里：start() 会删掉旧日志文件重新建，
    /// 那时写的 banner 会被一起删掉，等于没写。所以由 App 在服务启动后再调。
    func logAutostartStatus() {
        writeBanner("开机启动状态：\(Self.describe(loginItem.status))")
    }

    /// SMAppService.Status 的原始值转成人话 —— 只把布尔值丢给界面的话，
    /// 出问题时完全看不出是「没注册」还是「等用户批准」
    nonisolated private static func describe(_ s: SMAppService.Status) -> String {
        switch s {
        case .notRegistered: return "未注册（开关应为关）"
        case .enabled: return "已启用（开关应为开）"
        case .requiresApproval: return "等待用户在系统设置中批准"
        case .notFound: return "系统找不到该登录项（需要重新注册）"
        @unknown default: return "未知状态 \(s.rawValue)"
        }
    }

    func setAutostart(_ on: Bool) {
        do {
            if on {
                try loginItem.register()
            } else {
                try loginItem.unregister()
            }
            lastAutostartError = nil
        } catch {
            lastAutostartError = error.localizedDescription
        }
        refreshAutostart()
    }

    // MARK: 网络

    func refreshIP() {
        let p = Process()
        // ifconfig 在 /sbin 而不是 /usr/sbin —— 写错路径会让 run() 抛错，
        // 而原来的 guard-return 会静默吞掉这个错误，界面上就一直显示「—」
        p.executableURL = URL(fileURLWithPath: "/sbin/ifconfig")
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return }
        p.waitUntilExit()
        let text = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""

        var v6Fresh: String?
        var v6Deprecated: String?
        var v4: String?

        for line in text.split(separator: "\n") {
            let t = line.trimmingCharacters(in: .whitespaces)
            let parts = t.split(separator: " ").map(String.init)
            guard parts.count > 1 else { continue }

            if t.hasPrefix("inet6 ") {
                let addr = parts[1]
                // 跳过回环、链路本地、ULA
                if addr == "::1" || addr.hasPrefix("fe80") || addr.hasPrefix("fd") { continue }
                if t.contains("temporary") { continue }
                // 注意：deprecated 的地址「仍然能接受入站连接」。
                // 校园网/家用路由的静态分配地址经常被打上 deprecated，
                // 直接丢弃会导致界面上永远显示 IPv4 —— 这里降级保留而不是丢弃。
                if t.contains("deprecated") {
                    if v6Deprecated == nil { v6Deprecated = addr }
                } else if v6Fresh == nil {
                    v6Fresh = addr
                }
            } else if t.hasPrefix("inet ") {
                let addr = parts[1]
                if addr == "127.0.0.1" || addr.hasPrefix("169.254") { continue }
                if v4 == nil { v4 = addr }
            }
        }

        // 优先级：可用 IPv6 > deprecated IPv6 > IPv4
        // 跨公网访问时 IPv6 是唯一通路（校园网入站 IPv4 基本被防火墙拦）
        let primary = v6Fresh ?? v6Deprecated ?? v4 ?? "—"
        let secondary: String? = {
            if v6Fresh != nil || v6Deprecated != nil { return v4 }
            return nil
        }()

        if primary != localIP { localIP = primary }
        if secondary != altIP { altIP = secondary ?? "" }
    }

    /// 原始地址（用于 tooltip，方便看清完整地址）
    var rawAddress: String { format(localIP) }

    /// 连接地址：IPv6 必须加方括号，否则冒号会和端口分隔符混淆
    /// （框里显示带括号的规范形式，复制出去的也是它，直接能粘进 mstsc）
    var connectAddress: String { format(localIP) }

    /// 备用地址（通常是局域网 IPv4），只在有 IPv6 主地址时才展示
    var altAddress: String? {
        guard !altIP.isEmpty, altIP != localIP else { return nil }
        return format(altIP)
    }

    private func format(_ ip: String) -> String {
        guard ip != "—" else { return "—" }
        if ip.contains(":") {
            return ip.hasPrefix("[") ? "\(ip):\(Cfg.port)" : "[\(ip)]:\(Cfg.port)"
        }
        return "\(ip):\(Cfg.port)"
    }

    /// 地址会变（切换 Wi-Fi / 拔插网线 / 睡眠唤醒后重新 DHCP），定时校正
    private func startIPTimer() {
        ipTimer?.invalidate()
        ipTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshIP() }
        }
    }

    private func observeWake() {
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.refreshIP()
                // 唤醒后采集管线常处于半死状态，探测一下端口是否还活着
                if let self, case .running = self.state, !self.isPortListening() {
                    self.state = .stopped
                }
            }
        }
    }
}