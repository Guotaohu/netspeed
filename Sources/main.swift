import AppKit
import Darwin
import ServiceManagement

// MARK: - 读取网卡流量

struct Counters {
    var received: UInt64
    var sent: UInt64
}

/// 读取所有物理网卡（en*：Wi-Fi、有线、USB 共享网络）的累计收发字节数。
/// 不统计 utun（VPN）、lo0 等虚拟网卡，否则同一份流量会被算两次。
func readCounters() -> [UInt32: Counters] {
    var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0]
    var length = 0
    guard sysctl(&mib, UInt32(mib.count), nil, &length, nil, 0) == 0, length > 0 else { return [:] }

    // 两次调用之间列表可能变长，多留一些空间
    length += 4096
    var buffer = [UInt8](repeating: 0, count: length)
    guard sysctl(&mib, UInt32(mib.count), &buffer, &length, nil, 0) == 0 else { return [:] }

    var result: [UInt32: Counters] = [:]
    buffer.withUnsafeBytes { raw in
        var offset = 0
        while offset + MemoryLayout<if_msghdr>.size <= length {
            let header = raw.loadUnaligned(fromByteOffset: offset, as: if_msghdr.self)
            let messageLength = Int(header.ifm_msglen)
            guard messageLength > 0 else { break }

            if Int32(header.ifm_type) == RTM_IFINFO2,
               offset + MemoryLayout<if_msghdr2>.size <= length {
                let info = raw.loadUnaligned(fromByteOffset: offset, as: if_msghdr2.self)
                let index = UInt32(info.ifm_index)
                var name = [CChar](repeating: 0, count: Int(IF_NAMESIZE))
                if if_indextoname(index, &name) != nil, String(cString: name).hasPrefix("en") {
                    result[index] = Counters(received: info.ifm_data.ifi_ibytes,
                                             sent: info.ifm_data.ifi_obytes)
                }
            }
            offset += messageLength
        }
    }
    return result
}

/// 两次累计值之差。计数器变小说明网卡被重置，或 32 位计数器绕回了 0。
func delta(from old: UInt64, to new: UInt64) -> UInt64 {
    if new >= old { return new - old }
    let wrap: UInt64 = 1 << 32
    guard old < wrap else { return 0 }
    let wrapped = new + wrap - old
    return wrapped < wrap / 2 ? wrapped : 0
}

final class SpeedMeter {
    private var last = readCounters()
    private var lastTime = ProcessInfo.processInfo.systemUptime

    /// 返回自上次调用以来的平均速度（字节/秒）
    func sample() -> (down: Double, up: Double) {
        let now = readCounters()
        let time = ProcessInfo.processInfo.systemUptime
        let elapsed = max(time - lastTime, 0.001)

        var received: UInt64 = 0
        var sent: UInt64 = 0
        for (index, counters) in now {
            // 刚出现的网卡没有上一次的值，等下一秒再算
            guard let old = last[index] else { continue }
            received += delta(from: old.received, to: counters.received)
            sent += delta(from: old.sent, to: counters.sent)
        }
        last = now
        lastTime = time
        return (Double(received) / elapsed, Double(sent) / elapsed)
    }
}

// MARK: - 显示

/// 与“活动监视器”一致，按 1 KB = 1000 字节换算
func splitSpeed(_ bytesPerSecond: Double) -> (number: String, unit: String) {
    var value = bytesPerSecond / 1000
    var unit = "KB/s"
    for next in ["MB/s", "GB/s"] where value >= 999.5 {
        value /= 1000
        unit = next
    }
    let format = unit == "KB/s" || value >= 99.95 ? "%.0f" : "%.1f"
    return (String(format: format, value), unit)
}

func formatSpeed(_ bytesPerSecond: Double) -> String {
    let speed = splitSpeed(bytesPerSecond)
    return "\(speed.number) \(speed.unit)"
}

func styled(_ string: String, size: CGFloat, weight: NSFont.Weight, color: NSColor) -> NSAttributedString {
    NSAttributedString(string: string, attributes: [
        .font: NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight),
        .foregroundColor: color,
    ])
}

func strokeArrow(in rect: NSRect, up: Bool, lineWidth: CGFloat, color: NSColor) {
    let tip = up ? rect.maxY : rect.minY
    let tail = up ? rect.minY : rect.maxY
    let wing = tip + (up ? -1 : 1) * rect.width / 2
    let path = NSBezierPath()
    path.move(to: NSPoint(x: rect.midX, y: tail))
    path.line(to: NSPoint(x: rect.midX, y: tip))
    path.move(to: NSPoint(x: rect.minX, y: wing))
    path.line(to: NSPoint(x: rect.midX, y: tip))
    path.line(to: NSPoint(x: rect.maxX, y: wing))
    path.lineWidth = lineWidth
    path.lineCapStyle = .round
    path.lineJoinStyle = .round
    color.setStroke()
    path.stroke()
}

/// 状态栏图像：箭头、数字、单位各占一列，宽度固定。模板图像由系统按菜单栏深浅自动着色。
func renderImage(up: Double, down: Double) -> NSImage {
    let black = NSColor.black
    let numberWidth = ceil(styled("88.8", size: 9.5, weight: .semibold, color: black).size().width)
    let unitWidth = ceil(styled("MB/s", size: 8, weight: .medium, color: black).size().width)
    let numberRight = 9 + numberWidth
    let size = NSSize(width: numberRight + 2 + unitWidth, height: 22)

    let image = NSImage(size: size, flipped: false) { _ in
        for (speed, isUp, baseline) in [(up, true, CGFloat(12.5)), (down, false, CGFloat(2.5))] {
            // 没有流量时箭头变淡
            let arrowColor = black.withAlphaComponent(speed >= 500 ? 1 : 0.4)
            strokeArrow(in: NSRect(x: 1, y: baseline + 0.25, width: 5, height: 6.5), up: isUp, lineWidth: 1.2, color: arrowColor)

            let parts = splitSpeed(speed)
            let number = styled(parts.number, size: 9.5, weight: .semibold, color: black)
            let unit = styled(parts.unit, size: 8, weight: .medium, color: black.withAlphaComponent(0.7))
            // draw(with:) 不带选项时以基线定位
            number.draw(with: NSRect(x: numberRight - number.size().width, y: baseline, width: 0, height: 0))
            unit.draw(with: NSRect(x: numberRight + 2, y: baseline, width: 0, height: 0))
        }
        return true
    }
    image.isTemplate = true
    return image
}

/// 菜单顶部的面板：当前速度和最近 60 秒的曲线
@MainActor
final class SpeedPanel: NSView {
    static let capacity = 60
    private var down = [Double](repeating: 0, count: capacity)
    private var up = [Double](repeating: 0, count: capacity)

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 280, height: 132))
    }

    required init?(coder: NSCoder) { nil }

    func append(up newUp: Double, down newDown: Double) {
        up.append(newUp)
        up.removeFirst()
        down.append(newDown)
        down.removeFirst()
        needsDisplay = true
    }

    private var isDark: Bool {
        let match = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua, .vibrantLight, .vibrantDark])
        return match == .darkAqua || match == .vibrantDark
    }

    // 菜单背景是半透明材质，系统的 secondaryLabelColor 在上面会看不清，这里使用固定颜色
    private var primaryColor: NSColor { isDark ? .white : NSColor(white: 0, alpha: 0.88) }
    private var secondaryColor: NSColor { isDark ? NSColor(white: 1, alpha: 0.9) : NSColor(white: 0, alpha: 0.62) }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let blue = isDark ? NSColor(srgbRed: 0.42, green: 0.75, blue: 1, alpha: 1) : NSColor(srgbRed: 0, green: 0.42, blue: 0.95, alpha: 1)
        let orange = isDark ? NSColor(srgbRed: 1, green: 0.72, blue: 0.3, alpha: 1) : NSColor(srgbRed: 0.9, green: 0.45, blue: 0, alpha: 1)
        drawRow(title: "下载", values: down, isUp: false, color: blue, y: 70)
        drawRow(title: "上传", values: up, isUp: true, color: orange, y: 10)
    }

    private func drawRow(title: String, values: [Double], isUp: Bool, color: NSColor, y: CGFloat) {
        let left: CGFloat = 16
        strokeArrow(in: NSRect(x: left, y: y + 35.5, width: 6, height: 8), up: isUp, lineWidth: 1.6, color: color)
        styled(title, size: 11, weight: .medium, color: secondaryColor)
            .draw(with: NSRect(x: left + 12, y: y + 35, width: 0, height: 0))

        let parts = splitSpeed(values.last ?? 0)
        let number = styled(parts.number, size: 24, weight: .semibold, color: primaryColor)
        number.draw(with: NSRect(x: left, y: y + 8, width: 0, height: 0))
        styled(parts.unit, size: 11, weight: .medium, color: secondaryColor)
            .draw(with: NSRect(x: left + number.size().width + 4, y: y + 8, width: 0, height: 0))

        let peak = values.max() ?? 0
        let peakText = styled("峰值 \(formatSpeed(peak))", size: 10, weight: .regular, color: secondaryColor)
        peakText.draw(with: NSRect(x: bounds.width - 16 - peakText.size().width, y: y + 35, width: 0, height: 0))

        drawChart(values, scale: max(peak, 10_000), color: color,
                  in: NSRect(x: 128, y: y + 6, width: bounds.width - 16 - 128, height: 24))
    }

    private func drawChart(_ values: [Double], scale: Double, color: NSColor, in rect: NSRect) {
        let step = rect.width / CGFloat(values.count - 1)
        let line = NSBezierPath()
        for (index, value) in values.enumerated() {
            let point = NSPoint(x: rect.minX + CGFloat(index) * step,
                                y: rect.minY + rect.height * CGFloat(value / scale))
            if index == 0 { line.move(to: point) } else { line.line(to: point) }
        }
        let area = line.copy() as! NSBezierPath
        area.line(to: NSPoint(x: rect.maxX, y: rect.minY))
        area.line(to: NSPoint(x: rect.minX, y: rect.minY))
        area.close()
        NSGradient(starting: color.withAlphaComponent(0.45), ending: color.withAlphaComponent(0.05))?
            .draw(in: area, angle: -90)
        line.lineWidth = 1.5
        line.lineJoinStyle = .round
        line.lineCapStyle = .round
        color.setStroke()
        line.stroke()
    }
}

// MARK: - 应用

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let loginItem = NSMenuItem(title: "登录时自动启动", action: #selector(toggleLogin), keyEquivalent: "")
    private let meter = SpeedMeter()
    private let panel = SpeedPanel()

    func applicationDidFinishLaunching(_ notification: Notification) {
        let menu = NSMenu()
        menu.delegate = self
        let panelItem = NSMenuItem()
        panelItem.view = panel
        menu.addItem(panelItem)
        menu.addItem(.separator())
        loginItem.target = self
        menu.addItem(loginItem)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "退出 NetSpeed", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        statusItem.menu = menu
        show(up: 0, down: 0)

        let timer = Timer(timeInterval: 1, target: self, selector: #selector(tick), userInfo: nil, repeats: true)
        timer.tolerance = 0.1
        // .common：菜单打开时也继续刷新
        RunLoop.main.add(timer, forMode: .common)
    }

    func menuWillOpen(_ menu: NSMenu) {
        loginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off
    }

    @objc private func tick() {
        let speed = meter.sample()
        panel.append(up: speed.up, down: speed.down)
        show(up: speed.up, down: speed.down)
    }

    private func show(up: Double, down: Double) {
        statusItem.button?.image = renderImage(up: up, down: down)
        statusItem.button?.setAccessibilityLabel("上传 \(formatSpeed(up))，下载 \(formatSpeed(down))")
    }

    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            let alert = NSAlert()
            alert.messageText = "无法更改自动启动设置"
            alert.informativeText = error.localizedDescription
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
        }
    }
}

// MARK: - 自检（供自动构建使用）：NetSpeed --self-test 输出.png

@MainActor
func selfTest(imagePath: String) -> Never {
    precondition(formatSpeed(0) == "0 KB/s")
    precondition(formatSpeed(999_400) == "999 KB/s")
    precondition(formatSpeed(999_600) == "1.0 MB/s")
    precondition(formatSpeed(12_340_000) == "12.3 MB/s")
    precondition(formatSpeed(123_400_000) == "123 MB/s")
    precondition(delta(from: 10, to: 30) == 20)
    precondition(delta(from: (1 << 32) - 5, to: 5) == 10)
    precondition(delta(from: 1 << 40, to: 5) == 0)

    let meter = SpeedMeter()
    var peak = 0.0
    for _ in 0..<8 {
        Thread.sleep(forTimeInterval: 1)
        let speed = meter.sample()
        peak = max(peak, speed.down)
        print("↑ \(formatSpeed(speed.up))  ↓ \(formatSpeed(speed.down))")
    }

    // 预览图：浅色和深色下的状态栏与面板
    _ = NSApplication.shared
    let panel = SpeedPanel()
    for i in 0..<SpeedPanel.capacity {
        let t = Double(i)
        panel.append(up: 180_000 + 120_000 * sin(t / 4) + 60_000 * sin(t * 1.7),
                     down: 7_000_000 + 4_000_000 * sin(t / 7) + 1_300_000 * sin(t * 1.3))
    }
    let bar = renderImage(up: 345_000, down: 12_340_000)
    let idle = renderImage(up: 0, down: 0)
    let scale: CGFloat = 3
    let size = NSSize(width: 600, height: 190)
    let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * scale),
                                  pixelsHigh: Int(size.height * scale), bitsPerSample: 8,
                                  samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                  colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    bitmap.size = size
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
    for (column, name) in [NSAppearance.Name.aqua, .darkAqua].enumerated() {
        panel.appearance = NSAppearance(named: name)
        NSAppearance(named: name)!.performAsCurrentDrawingAppearance {
            let origin = NSPoint(x: CGFloat(column) * 300, y: 0)
            NSColor.windowBackgroundColor.setFill()
            NSRect(x: origin.x, y: 0, width: 300, height: size.height).fill()
            for (image, x) in [(bar, CGFloat(20)), (idle, CGFloat(120))] {
                let tinted = NSImage(size: image.size, flipped: false) { rect in
                    image.draw(in: rect)
                    (column == 0 ? NSColor.black : .white).setFill()
                    rect.fill(using: .sourceIn)
                    return true
                }
                tinted.draw(in: NSRect(origin: NSPoint(x: origin.x + x, y: 155), size: image.size))
            }
            let move = NSAffineTransform()
            move.translateX(by: origin.x + 10, yBy: 10)
            NSGraphicsContext.saveGraphicsState()
            move.concat()
            panel.draw(panel.bounds)
            NSGraphicsContext.restoreGraphicsState()
        }
    }
    try! bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: imagePath))
    print("peak_down_bytes=\(Int(peak))")
    exit(0)
}

if let flag = CommandLine.arguments.firstIndex(of: "--self-test"), flag + 1 < CommandLine.arguments.count {
    MainActor.assumeIsolated { selfTest(imagePath: CommandLine.arguments[flag + 1]) }
}

// 必须先初始化 NSApplication，再创建状态栏项目
let app = NSApplication.shared
let delegate = MainActor.assumeIsolated { AppDelegate() }
MainActor.assumeIsolated {
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}
