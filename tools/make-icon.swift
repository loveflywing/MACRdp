// make-icon.swift —— MacRDP 应用图标生成器
//
// 用途：由 assets/macrdp-logo.svg 的路径数据，用 CoreGraphics 精确重绘全套
//       PNG 尺寸并组装 AppIcon.icns。不依赖浏览器/WebKit 渲染，避免
//       「无头截图受视口影响导致某一档空白/半幅」的问题（见 README「图标资产」）。
//
// 用法：
//   swiftc -O tools/make-icon.swift -o /tmp/make-icon
//   /tmp/make-icon --out /tmp/iconwork            # 生成 7 档 PNG + iconset + icns
//   /tmp/make-icon --out /tmp/iconwork --apple-grid  # 额外按 Apple 858/1024 网格缩放出图
//
// 关键设计：
//   1. 只在最外层翻一次坐标系（CG 原点左下 / SVG 原点左上）。内部子变换保持 SVG 的
//      y-down 语义，再翻就会上下颠倒。
//   2. 苹果轮廓与两个箭头合并成一条路径，用 .evenOdd 填充规则实现「箭头镂空、
//      透出底板深灰」。用 .clear 混合模式在带渐变底板的上下文里不可靠。
//   3. --apple-grid 模式会把整个图形（底板+符号）等比缩到 Apple 官方图标网格：
//      1024 画布下底板 858×858、四周留白 83。系统 App（Notes/Mail/Music/Calendar/
//      Photos/Calculator）实测均为此值。不缩放则底板 992、留白 16，在 Dock 里偏大。

import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

// MARK: - 参数

struct Options {
    var outDir = "/tmp/iconwork"
    var appleGrid = false
}

func parseArgs() -> Options {
    var o = Options()
    var it = CommandLine.arguments.dropFirst().makeIterator()
    while let a = it.next() {
        switch a {
        case "--out": if let v = it.next() { o.outDir = v }
        case "--apple-grid": o.appleGrid = true
        case "-h", "--help":
            print("usage: make-icon [--out DIR] [--apple-grid]")
            exit(0)
        default: break
        }
    }
    return o
}

// MARK: - 几何常量（1024 画布，SVG 用户坐标）

let canvas: CGFloat = 1024
// 底板用 macOS squircle（超椭圆 n=4.2），与原稿 generate_macrdp_logo.py 完全一致：
//   A=496, CX=CY=512, N=4.2, STEPS=96
// 不能用 CGPath(roundedRect:) —— 圆角矩形和超椭圆的转角弧线不同，
// 叠加对比时转角处会差出明显的一圈（实测差异 3.32% 里有相当一部分来自这里）。
let squircleA: CGFloat = 496
let squircleN: CGFloat = 4.2
let squircleSteps = 96
let symbolOffset = CGPoint(x: 80, y: 70)
let symbolScale: CGFloat = 36      // 24×24 网格 → 864

// Apple 官方图标网格：底板 858×858，边距 83
let appleGridSide: CGFloat = 858

// MARK: - 底板路径

/// macOS squircle：|x/a|^n + |y/a|^n = 1 的参数化。
/// 与原稿同一个公式、同一组参数，保证转角形状逐像素对齐。
func squirclePath() -> CGPath {
    let p = CGMutablePath()
    for i in 0..<squircleSteps {
        let t = 2 * Double.pi * Double(i) / Double(squircleSteps)
        let c = cos(t), s = sin(t)
        let px = 512 + squircleA * copysign(pow(abs(c), 2 / squircleN), c)
        let py = 512 + squircleA * copysign(pow(abs(s), 2 / squircleN), s)
        if i == 0 { p.move(to: CGPoint(x: px, y: py)) }
        else { p.addLine(to: CGPoint(x: px, y: py)) }
    }
    p.closeSubpath()
    return p
}

// MARK: - 路径

/// 苹果本体（含水滴形叶子顶端的空洞），24×24 网格。
///
/// ⚠️ 这些数值不是手抄的 —— 用 tools/svgpath2cg.py 从原稿 path 数据机械解析得出。
///    第一版我手工换算相对贝塞尔，错了 6 处控制点，全集中在右侧缺口（x≈18~21），
///    导致缺口形状与用户原稿对不上。手抄这条路走不通，必须脚本化。
///    原稿 path 里还有一处缺空格的粘连（`3.0391.52` 本意是 `3.039` 和 `1.52`），
///    解析器已能处理。
func applePath() -> CGMutablePath {
    let p = CGMutablePath()
    p.move(to: CGPoint(x: 12.152, y: 6.896))
    p.addCurve(to: CGPoint(x: 8.192, y: 5.856), control1: CGPoint(x: 11.204, y: 6.896), control2: CGPoint(x: 9.737, y: 5.818))
    p.addCurve(to: CGPoint(x: 3.231, y: 8.870), control1: CGPoint(x: 6.152, y: 5.883), control2: CGPoint(x: 4.282, y: 7.039))
    p.addCurve(to: CGPoint(x: 4.750, y: 20.960), control1: CGPoint(x: 1.114, y: 12.545), control2: CGPoint(x: 2.685, y: 17.973))
    p.addCurve(to: CGPoint(x: 8.542, y: 23.999), control1: CGPoint(x: 5.763, y: 22.414), control2: CGPoint(x: 6.958, y: 24.050))
    p.addCurve(to: CGPoint(x: 12.477, y: 23.012), control1: CGPoint(x: 10.062, y: 23.934), control2: CGPoint(x: 10.632, y: 23.012))
    p.addCurve(to: CGPoint(x: 16.437, y: 23.960), control1: CGPoint(x: 14.308, y: 23.012), control2: CGPoint(x: 14.827, y: 23.999))
    p.addCurve(to: CGPoint(x: 20.113, y: 21.012), control1: CGPoint(x: 18.074, y: 23.934), control2: CGPoint(x: 19.113, y: 22.480))
    p.addCurve(to: CGPoint(x: 21.775, y: 17.597), control1: CGPoint(x: 21.269, y: 19.324), control2: CGPoint(x: 21.749, y: 17.687))
    p.addCurve(to: CGPoint(x: 18.555, y: 12.740), control1: CGPoint(x: 21.736, y: 17.584), control2: CGPoint(x: 18.593, y: 16.376))
    p.addCurve(to: CGPoint(x: 21.152, y: 8.181), control1: CGPoint(x: 18.529, y: 9.700), control2: CGPoint(x: 21.035, y: 8.246))
    p.addCurve(to: CGPoint(x: 16.762, y: 5.805), control1: CGPoint(x: 19.723, y: 6.091), control2: CGPoint(x: 17.529, y: 5.857))
    p.addCurve(to: CGPoint(x: 12.152, y: 6.895), control1: CGPoint(x: 14.762, y: 5.649), control2: CGPoint(x: 13.087, y: 6.895))
    p.closeSubpath()
    // 叶子
    p.move(to: CGPoint(x: 15.530, y: 3.830))
    p.addCurve(to: CGPoint(x: 16.775, y: 0.000), control1: CGPoint(x: 16.373, y: 2.818), control2: CGPoint(x: 16.930, y: 1.403))
    p.addCurve(to: CGPoint(x: 13.243, y: 1.818), control1: CGPoint(x: 15.568, y: 0.052), control2: CGPoint(x: 14.113, y: 0.805))
    p.addCurve(to: CGPoint(x: 11.970, y: 5.532), control1: CGPoint(x: 12.463, y: 2.714), control2: CGPoint(x: 11.789, y: 4.156))
    p.addCurve(to: CGPoint(x: 15.529, y: 3.831), control1: CGPoint(x: 13.308, y: 5.636), control2: CGPoint(x: 14.685, y: 4.844))
    p.closeSubpath()
    return p
}

/// 右向箭头（远端/连接方向）。
func arrowOutPath() -> CGMutablePath {
    let p = CGMutablePath()
    p.move(to: CGPoint(x: 8.4, y: 11.6)); p.addLine(to: CGPoint(x: 12.3, y: 15.8))
    p.addLine(to: CGPoint(x: 8.4, y: 20)); p.addLine(to: CGPoint(x: 6.8, y: 18.6))
    p.addLine(to: CGPoint(x: 9.3, y: 15.8)); p.addLine(to: CGPoint(x: 6.8, y: 13)); p.closeSubpath()
    return p
}

/// 左向箭头（本机/回程方向）。
func arrowInPath() -> CGMutablePath {
    let p = CGMutablePath()
    p.move(to: CGPoint(x: 17.3, y: 10.5)); p.addLine(to: CGPoint(x: 14.8, y: 13.3))
    p.addLine(to: CGPoint(x: 17.3, y: 16.1)); p.addLine(to: CGPoint(x: 15.7, y: 17.5))
    p.addLine(to: CGPoint(x: 11.8, y: 13.3)); p.addLine(to: CGPoint(x: 15.7, y: 9.1)); p.closeSubpath()
    return p
}

// MARK: - 渲染

func renderIcon(px: Int, appleGrid: Bool) -> CGImage? {
    let cs = CGColorSpaceCreateDeviceRGB()
    guard let ctx = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8,
                             bytesPerRow: 0, space: cs,
                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }

    ctx.clear(CGRect(x: 0, y: 0, width: px, height: px))

    // 外层：缩放到目标像素，并翻转成 y-down。全局只翻这一次。
    let k = CGFloat(px) / canvas
    ctx.scaleBy(x: k, y: k)
    ctx.translateBy(x: 0, y: canvas)
    ctx.scaleBy(x: 1, y: -1)

    // 进入 Apple 网格模式时，把整个图形（底板+符号）以 1024 画布中心为基准等比缩小。
    // 底板跨度 = 2*496 = 992，要压到 858。
    if appleGrid {
        let f = appleGridSide / (squircleA * 2)          // 858/992
        ctx.translateBy(x: canvas / 2, y: canvas / 2)
        ctx.scaleBy(x: f, y: f)
        ctx.translateBy(x: -canvas / 2, y: -canvas / 2)
    }

    // 1) 底板：squircle 超椭圆 + 对角线性渐变（与原稿同公式）
    let bg = squirclePath()
    ctx.saveGState()
    ctx.addPath(bg)
    ctx.clip()
    let colors = [
        CGColor(red: 0x36/255.0, green: 0x3b/255.0, blue: 0x42/255.0, alpha: 1),
        CGColor(red: 0x26/255.0, green: 0x2a/255.0, blue: 0x30/255.0, alpha: 1)
    ] as CFArray
    if let g = CGGradient(colorsSpace: cs, colors: colors, locations: [0, 1]) {
        ctx.drawLinearGradient(g,
                               start: CGPoint(x: 16, y: 16),
                               end: CGPoint(x: 1008, y: 1008),
                               options: [])
    }
    ctx.restoreGState()

    // 2) 苹果 + 双箭头：合并成一条路径，evenOdd 让箭头挖空
    let combined = CGMutablePath()
    combined.addPath(applePath())
    combined.addPath(arrowOutPath())
    combined.addPath(arrowInPath())

    ctx.saveGState()
    ctx.translateBy(x: symbolOffset.x, y: symbolOffset.y)
    ctx.scaleBy(x: symbolScale, y: symbolScale)
    ctx.addPath(combined)
    ctx.setFillColor(CGColor(gray: 1, alpha: 1))
    ctx.fillPath(using: .evenOdd)
    ctx.restoreGState()

    return ctx.makeImage()
}

func writePNG(_ img: CGImage, to url: URL) -> Bool {
    guard let d = CGImageDestinationCreateWithURL(url as CFURL,
                                                  UTType.png.identifier as CFString, 1, nil) else { return false }
    CGImageDestinationAddImage(d, img, nil)
    return CGImageDestinationFinalize(d)
}

// MARK: - 主流程

let opt = parseArgs()
let out = URL(fileURLWithPath: opt.outDir, isDirectory: true)
try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

let sizes = [16, 32, 64, 128, 256, 512, 1024]
var rendered: [Int: CGImage] = [:]
for px in sizes {
    guard let img = renderIcon(px: px, appleGrid: opt.appleGrid) else {
        print("❌ 渲染失败 \(px)")
        continue
    }
    rendered[px] = img
    let prefix = opt.appleGrid ? "g" : "n"
    let p = out.appendingPathComponent("\(prefix)_\(px).png")
    if writePNG(img, to: p) { print("✓ \(prefix)_\(px).png") }
}

// 组装 iconset → icns
let iconset = out.appendingPathComponent("AppIcon.iconset")
try? FileManager.default.removeItem(at: iconset)
try? FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)

let mapping: [(Int, String)] = [
    (16,   "icon_16x16.png"),
    (32,   "icon_16x16@2x.png"),
    (32,   "icon_32x32.png"),
    (64,   "icon_32x32@2x.png"),
    (128,  "icon_128x128.png"),
    (256,  "icon_128x128@2x.png"),
    (256,  "icon_256x256.png"),
    (512,  "icon_256x256@2x.png"),
    (512,  "icon_512x512.png"),
    (1024, "icon_512x512@2x.png"),
]
for (px, name) in mapping {
    guard let img = rendered[px] else { continue }
    _ = writePNG(img, to: iconset.appendingPathComponent(name))
}

let icns = out.appendingPathComponent(opt.appleGrid ? "AppIcon_grid.icns" : "AppIcon.icns")
let proc = Process()
proc.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
proc.arguments = ["-c", "icns", iconset.path, "-o", icns.path]
try? proc.run()
proc.waitUntilExit()
if proc.terminationStatus == 0 {
    let sz = ((try? FileManager.default.attributesOfItem(atPath: icns.path)[.size]) as? Int) ?? 0
    print("✓ \(icns.lastPathComponent)  \(sz / 1024) KB")
} else {
    print("❌ iconutil 失败")
}