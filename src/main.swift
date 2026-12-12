import AppKit
import SwiftUI
import Combine

// MARK: - App 委托

// AppDelegate 的所有回调都在主线程，标注 @MainActor 才能访问
// @MainActor 隔离的 ServerController（AppKit delegate 本就是主线程语义）
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    var controller: ServerController?
    private var window: NSWindow?
    private var statusItem: NSStatusItem?
    /// 跟着 controller.state 重绘菜单栏
    private var stateObserver: AnyCancellable?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Controller 是 @MainActor 隔离的，必须在主线程上下文创建。
        // 这个回调本身就是 MainActor 上下文，比在 main.swift 顶层写 let 更安全
        // （顶层代码在 Swift 6 下是 nonisolated 的）。
        let ctl = ServerController()
        controller = ctl
        installTerminationSignals()

        // 常规 App：有 Dock 图标、可切换窗口，符合「桌面工具」的定位
        NSApp.setActivationPolicy(.regular)
        buildMenu()
        openWindow()
        NSApp.activate(ignoringOtherApps: true)
        setupStatusItem(ctl)

        // 无人值守启动（开机自启）时直接把服务拉起来
        if ProcessInfo.processInfo.environment["AUTOSTART_SERVER"] == "1" || !ctl.isPortListening() {
            ctl.start()
        }
        // 放在 start() 之后：start() 会重建日志文件，之前的 banner 会被清掉
        ctl.logAutostartStatus()
    }

    // MARK: 菜单栏状态项
    //
    // 这是个后台服务型 App，窗口关了服务还在跑。菜单栏常驻图标让用户
    // 随时看到状态、随时启停，不用把窗口找回来。

    private func setupStatusItem(_ ctl: ServerController) {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.menu = buildStatusMenu(ctl)

        if let button = item.button {
            // 优先用专属 template 素材：纯黑+alpha，系统自动适配明暗菜单栏。
            // 缺素材时退回 SF Symbol 的苹果标志。
            if let img = Bundle.main.image(forResource: "MacRDPStatusBarTemplate") {
                img.isTemplate = true
                button.image = img
            } else {
                button.image = NSImage(systemSymbolName: "apple.logo",
                                       accessibilityDescription: "MacRDP")
                button.image?.isTemplate = true
            }
            button.imagePosition = .imageOnly
            button.toolTip = "MacRDP — 正在共享这台 Mac 的桌面"
        }

        statusItem = item

        // 状态变化时更新图标透明度：停止时半透明，一眼分辨
        stateObserver = ctl.$state
            .receive(on: RunLoop.main)
            .sink { [weak self] st in
                self?.statusItem?.button?.appearsDisabled = !st.isRunning
                self?.refreshStatusMenu()
            }
    }

    private func buildStatusMenu(_ ctl: ServerController) -> NSMenu {
        let m = NSMenu()

        let openIt = NSMenuItem(title: "打开主窗口",
                                action: #selector(reopen), keyEquivalent: "")
        openIt.target = self
        m.addItem(openIt)

        m.addItem(.separator())

        let toggleIt = NSMenuItem(title: ctl.state.isRunning ? "停止共享" : "开始共享",
                                  action: #selector(toggleService), keyEquivalent: "")
        toggleIt.target = self
        m.addItem(toggleIt)

        m.addItem(.separator())

        let quitIt = NSMenuItem(title: "退出 MacRDP", action: #selector(quit), keyEquivalent: "q")
        quitIt.target = self
        m.addItem(quitIt)

        return m
    }

    private func refreshStatusMenu() {
        guard let ctl = controller, let item = statusItem else { return }
        item.menu = buildStatusMenu(ctl)
        let n = ctl.stats.clients
        item.button?.toolTip = n > 0
            ? "MacRDP — \(n) 个会话进行中"
            : (ctl.state.isRunning ? "MacRDP — 正在共享这台 Mac 的桌面" : "MacRDP — 已停止")
    }

    @objc private func toggleService() {
        controller?.toggle()
    }

    /// 关窗不退出：服务仍在后台跑，Dock 图标留着可点回来
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    /// 真正退出时收拾子进程，否则会留下孤儿 shadow 进程占着端口，
    /// 下次启动时界面会「接管」到一个控制不了的实例
    func applicationWillTerminate(_ notification: Notification) {
        controller?.shutdown()
    }

    /// 把 SIGTERM / SIGINT / SIGHUP 转成 AppKit 的正常退出流程。
    ///
    /// 为什么需要：
    ///   AppKit 默认不接管这三个信号，进程收到就被系统直接杀掉，
    ///   applicationWillTerminate 根本不会执行 —— 于是 shadow 子进程成了孤儿，
    ///   3389 端口被它一个人占着，下次启动界面还以为服务在跑却控制不了。
    ///   （实测：kill -TERM 后 App 消失了，freerdp-shadow-cli 还活着）
    ///
    /// 做法：signal handler 只做一件异步安全的事 —— 往主线程投递一个 block，
    ///   真正的 shutdown 逻辑留在主线程跑，避免在信号上下文里碰 Swift 运行时。
    ///   shutdown() 本身是同步的（terminate → 等 0.6s → SIGKILL），
    ///   所以即便随后退出，子进程也已经被收拾干净。
    private func installTerminationSignals() {
        for sig in [SIGTERM, SIGINT, SIGHUP] {
            signal(sig, { s in
                DispatchQueue.main.async {
                    NSApp.terminate(nil)
                }
                // 防御：万一主线程卡死，兜底恢复默认处理，让再次的信号能生效
                signal(s, SIG_DFL)
            })
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { openWindow() }
        return true
    }

    @objc private func reopen() { openWindow() }

    @objc private func quit() {
        // 不在这里杀服务：服务进程独立于 App，关掉界面不应中断正在进行的远程会话
        NSApp.terminate(nil)
    }

    // MARK: 窗口

    private func openWindow() {
        if let w = window {
            w.makeKeyAndOrderFront(nil)
            return
        }
        guard let ctl = controller else { return }

        let hosting = NSHostingController(rootView: ContentView(ctl: ctl))
        // ★ 让 SwiftUI 自己决定窗口该多大。
        //   .preferredContentSize 表示「AppKit 读 rootView 的固有尺寸（preferredContentSize）
        //   当作窗口内容尺寸」。ContentView 的根视图已经固定了宽度、高度由内容自然决定，
        //   于是窗口高度 = 内容高度，展开日志 / 画质面板时自己就长高，不需要任何常量。
        //
        //   踩过的两个坑（都写在这里避免重犯）：
        //   ① 设成 [] 时 AppKit 完全不参与：窗口停在 setContentSize 的初值，
        //      展开面板也不变高 —— 除非另外手动测量+发通知，那是又一套要维护的机制。
        //   ② 什么都不设 + 根视图带 .frame(maxHeight: .infinity) 时，
        //      内容没有固有高度，AppKit 套用默认大尺寸（实测 965pt），
        //      内容在里面垂直居中 → 上下各一大片空白。
        hosting.sizingOptions = .preferredContentSize
        let w = NSWindow(contentViewController: hosting)

        // 顺序有讲究：先定 styleMask，再改标题栏外观，否则会被重置
        w.styleMask = [.titled, .closable, .miniaturizable, .fullSizeContentView]
        w.title = "MacRDP"
        w.titlebarAppearsTransparent = true
        w.titleVisibility = .hidden
        w.isMovableByWindowBackground = true
        w.backgroundColor = .clear
        w.isOpaque = false
        w.isReleasedWhenClosed = false
        // ★ 不手写 setContentSize。
        //   之前写 setContentSize(width: T.width, height: 内容高度) 是错的：
        //   .preferredContentSize 模式下窗口尺寸本来就由 SwiftUI 的固有尺寸决定，
        //   再手动设一遍等于覆盖它，且我传的高度含了标题栏偏差 →
        //   实测「停止」按钮下方多出 57pt 空白（代码里 bottom padding 只有 16pt）。
        //   交给 hosting 全权决定：宽度由根视图的 .frame(width: T.width) 固定，
        //   高度由内容自然撑开，展开/收起面板时窗口自动跟随。
        w.center()
        w.makeKeyAndOrderFront(nil)
        window = w

        // 取证开关留着：以后窗口尺寸再出怪事，AUTOSIZE_DEBUG=1 就能看到
        // fittingSize / contentLayoutRect / frame 的真实数值，不用靠截图猜。
        if ProcessInfo.processInfo.environment["AUTOSIZE_DEBUG"] == "1" {
            let v = hosting.view
            print("[autosize] fittingSize=\(v.fittingSize)")
            print("[autosize] hosting.preferredContentSize=\(hosting.preferredContentSize)")
            print("[autosize] window.frame=\(w.frame)")
            print("[autosize] window.contentLayoutRect=\(w.contentLayoutRect)")
        }
    }

    // MARK: 菜单

    private func buildMenu() {
        let main = NSMenu()

        let appItem = NSMenuItem()
        main.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(
            withTitle: "关于 MacRDP",
            action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
            keyEquivalent: ""
        )
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "打开主窗口", action: #selector(reopen), keyEquivalent: "n").target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "退出 MacRDP", action: #selector(quit), keyEquivalent: "q").target = self
        appItem.submenu = appMenu

        // 标准编辑菜单：让日志可以复制
        let editItem = NSMenuItem()
        main.addItem(editItem)
        let edit = NSMenu(title: "编辑")
        edit.addItem(withTitle: "复制", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit

        NSApp.mainMenu = main
    }
}

// MARK: - 入口
//
// 顶层代码在 Swift 6 下是 nonisolated 的，而 AppDelegate 现在是 @MainActor，
// 所以初始化必须显式跳到主 actor 上。assumeIsolated 在这里是安全的：
// main.swift 的顶层语句本来就跑在主线程。

let app = NSApplication.shared
MainActor.assumeIsolated {
    let delegate = AppDelegate()
    app.delegate = delegate
    // 强引用住，否则 delegate 会被立即释放
    objc_setAssociatedObject(app, "macrdp.delegate", delegate, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
}

app.run()