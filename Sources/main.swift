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
func formatSpeed(_ bytesPerSecond: Double) -> String {
    var value = bytesPerSecond / 1000
    var unit = "KB/s"
    for next in ["MB/s", "GB/s"] where value >= 999.5 {
        value /= 1000
        unit = next
    }
    if unit == "KB/s" || value >= 99.95 {
        return String(format: "%.0f %@", value, unit)
    }
    return String(format: "%.1f %@", value, unit)
}

/// 把两行文字画成模板图片，系统会按菜单栏深浅自动变色。宽度固定，数字变化时不会左右跳动。
func renderImage(up: Double, down: Double) -> NSImage {
    let attributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .medium),
        .foregroundColor: NSColor.black,
    ]
    func text(_ string: String) -> NSAttributedString {
        NSAttributedString(string: string, attributes: attributes)
    }

    let arrowWidth: CGFloat = 10
    let size = NSSize(width: arrowWidth + ceil(text("888 MB/s").size().width) + 1, height: 22)
    let rows = [("↑", formatSpeed(up), CGFloat(10.5)), ("↓", formatSpeed(down), CGFloat(0.5))]

    let image = NSImage(size: size, flipped: false) { _ in
        for (arrow, speed, y) in rows {
            let value = text(speed)
            text(arrow).draw(at: NSPoint(x: 0, y: y))
            value.draw(at: NSPoint(x: size.width - value.size().width, y: y))
        }
        return true
    }
    image.isTemplate = true
    return image
}

// MARK: - 应用

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let loginItem = NSMenuItem(title: "登录时自动启动", action: #selector(toggleLogin), keyEquivalent: "")
    private let meter = SpeedMeter()

    func applicationDidFinishLaunching(_ notification: Notification) {
        let menu = NSMenu()
        menu.delegate = self
        loginItem.target = self
        menu.addItem(loginItem)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "退出", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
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

    let image = renderImage(up: 345_000, down: 12_340_000)
    let scale: CGFloat = 8
    let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(image.size.width * scale),
                                  pixelsHigh: Int(image.size.height * scale), bitsPerSample: 8,
                                  samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                  colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
    let area = NSRect(x: 0, y: 0, width: bitmap.pixelsWide, height: bitmap.pixelsHigh)
    NSColor.white.setFill()
    area.fill()
    image.draw(in: area)
    try! bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: imagePath))
    print("peak_down_bytes=\(Int(peak))")
    exit(0)
}

if let flag = CommandLine.arguments.firstIndex(of: "--self-test"), flag + 1 < CommandLine.arguments.count {
    selfTest(imagePath: CommandLine.arguments[flag + 1])
}

// 必须先初始化 NSApplication，再创建状态栏项目
let app = NSApplication.shared
let delegate = MainActor.assumeIsolated { AppDelegate() }
MainActor.assumeIsolated {
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}
