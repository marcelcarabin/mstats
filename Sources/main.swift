import AppKit
import ServiceManagement
import UserNotifications

// Mstats: CPU and RAM usage as two small columns in the menu bar, then a thermometer that turns red when the CPU is too hot.

let host = mach_host_self()

/// Busy and total CPU ticks since boot, summed over all cores.
func cpuTicks() -> (busy: UInt64, total: UInt64)? {
    var info = host_cpu_load_info()
    var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info_data_t>.size / MemoryLayout<integer_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            host_statistics(host, HOST_CPU_LOAD_INFO, $0, &count)
        }
    }
    guard kr == KERN_SUCCESS else { return nil }
    let user = UInt64(info.cpu_ticks.0), system = UInt64(info.cpu_ticks.1)
    let idle = UInt64(info.cpu_ticks.2), nice = UInt64(info.cpu_ticks.3)
    return (user + system + nice, user + system + nice + idle)
}

/// Used memory as a fraction of physical memory: app memory + wired + compressed, without file cache.
func ramUsage() -> Double? {
    var stats = vm_statistics64()
    var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
    let kr = withUnsafeMutablePointer(to: &stats) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            host_statistics64(host, HOST_VM_INFO64, $0, &count)
        }
    }
    guard kr == KERN_SUCCESS else { return nil }
    let page = Double(sysconf(_SC_PAGESIZE))
    let pages = Double(stats.active_count) + Double(stats.inactive_count) + Double(stats.speculative_count)
        + Double(stats.wire_count) + Double(stats.compressor_page_count)
        - Double(stats.purgeable_count) - Double(stats.external_page_count)
    return max(0, min(1, pages * page / Double(ProcessInfo.processInfo.physicalMemory)))
}

/// Used space on the startup disk; free space counts what macOS can purge on demand, as Finder does.
func diskUsage() -> Double? {
    let url = URL(fileURLWithPath: "/")
    guard let v = try? url.resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityForImportantUsageKey]),
          let total = v.volumeTotalCapacity, total > 0,
          let free = v.volumeAvailableCapacityForImportantUsage else { return nil }
    return max(0, min(1, 1 - Double(free) / Double(total)))
}

// The temperature sensors are HID services read through IOKit calls that have no public header, so they are looked up by name.
typealias HIDCreate = @convention(c) (CFAllocator?) -> Unmanaged<CFTypeRef>?
typealias HIDSetMatching = @convention(c) (CFTypeRef, CFDictionary) -> Int32
typealias HIDCopyServices = @convention(c) (CFTypeRef) -> Unmanaged<CFArray>?
typealias HIDCopyProperty = @convention(c) (CFTypeRef, CFString) -> Unmanaged<CFTypeRef>?
typealias HIDCopyEvent = @convention(c) (CFTypeRef, Int64, Int32, Int64) -> Unmanaged<CFTypeRef>?
typealias HIDFloatValue = @convention(c) (CFTypeRef, Int32) -> Double

let iokit = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY)
func hidCall<T>(_ name: String) -> T? { dlsym(iokit, name).map { unsafeBitCast($0, to: T.self) } }
let hidCopyServices: HIDCopyServices? = hidCall("IOHIDEventSystemClientCopyServices")
let hidCopyProperty: HIDCopyProperty? = hidCall("IOHIDServiceClientCopyProperty")
let hidCopyEvent: HIDCopyEvent? = hidCall("IOHIDServiceClientCopyEvent")
let hidFloatValue: HIDFloatValue? = hidCall("IOHIDEventGetFloatValue")

/// A client that sees only the temperature sensors (vendor usage page 0xff00, usage 5).
let hidClient: CFTypeRef? = {
    guard let create: HIDCreate = hidCall("IOHIDEventSystemClientCreate"),
          let setMatching: HIDSetMatching = hidCall("IOHIDEventSystemClientSetMatching"),
          let client = create(kCFAllocatorDefault)?.takeRetainedValue() else { return nil }
    _ = setMatching(client, ["PrimaryUsagePage": 0xff00, "PrimaryUsage": 5] as CFDictionary)
    return client
}()

/// Hottest CPU sensor in °C: the die sensors of the power manager and of the core clusters. No root needed.
func cpuTemp() -> Double? {
    guard let hidClient, let hidCopyServices, let hidCopyProperty, let hidCopyEvent, let hidFloatValue,
          let services = hidCopyServices(hidClient)?.takeRetainedValue() as? [CFTypeRef] else { return nil }
    let temperature: Int64 = 15   // kIOHIDEventTypeTemperature; its value field is the type shifted left 16 bits
    var hottest: Double?
    for service in services {
        guard let name = hidCopyProperty(service, "Product" as CFString)?.takeRetainedValue() as? String,
              name.contains("tdie") || name.contains("MTR Temp"),
              let event = hidCopyEvent(service, temperature, 0, 0)?.takeRetainedValue() else { continue }
        let value = hidFloatValue(event, Int32(temperature << 16))
        if value > 0, value < 150 { hottest = max(hottest ?? value, value) }
    }
    return hottest
}

func percent(_ v: Double?) -> String { v.map { "\(Int(($0 * 100).rounded()))%" } ?? "–" }
func degrees(_ v: Double?) -> String { v.map { "\(Int($0.rounded()))°" } ?? "–" }

/// The CPU counts as too hot from this temperature in °C, until it is 10° below it again.
/// Change it with `defaults write <bundle id> hotAt 90`, or for one run with `-hotAt 90`.
let hotAt: Double = { let v = UserDefaults.standard.double(forKey: "hotAt"); return v > 0 ? v : 95 }()

/// The thermometer, then the text columns (small label above, value below). A template image, so the menu bar
/// colours it, except while hot: then the thermometer is red and the text is drawn in `textColor`.
func render(_ items: [(String, String)], hot: Bool, textColor: NSColor = .black) -> NSImage {
    let labelAttrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 7, weight: .medium), .foregroundColor: textColor]
    let valueAttrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .regular), .foregroundColor: textColor]
    let column = ceil(("100%" as NSString).size(withAttributes: valueAttrs).width)
    let gap: CGFloat = 8
    var symbol = NSImage(systemSymbolName: "thermometer.medium", accessibilityDescription: "CPU temperature")
    if hot { symbol = symbol?.withSymbolConfiguration(.init(paletteColors: [.systemRed])) }
    let symbolHeight: CGFloat = 16   // the height of the system icons in the menu bar
    let symbolWidth = symbol.map { ceil($0.size.width * symbolHeight / $0.size.height) } ?? 0
    // The last column is only as wide as its own text, so no blank space trails the image before the next menu bar item.
    let lastWidth = items.last.map {
        ceil(max(($0.0 as NSString).size(withAttributes: labelAttrs).width, ($0.1 as NSString).size(withAttributes: valueAttrs).width))
    } ?? column
    let textWidth = CGFloat(items.count - 1) * (column + gap) + lastWidth
    let size = NSSize(width: textWidth + 4 + symbolWidth, height: 22)
    let image = NSImage(size: size, flipped: false) { _ in
        symbol?.draw(in: NSRect(x: 0, y: 3, width: symbolWidth, height: symbolHeight))
        for (i, item) in items.enumerated() {
            let x = symbolWidth + 4 + CGFloat(i) * (column + gap)
            (item.0 as NSString).draw(at: NSPoint(x: x, y: 12), withAttributes: labelAttrs)
            (item.1 as NSString).draw(at: NSPoint(x: x, y: -2), withAttributes: valueAttrs)
        }
        return true
    }
    image.isTemplate = !hot
    return image
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, UNUserNotificationCenterDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let loginItem = NSMenuItem(title: "Launch at Login", action: #selector(toggleLogin), keyEquivalent: "")
    var last = cpuTicks()
    let tempItem = NSMenuItem(title: "CPU temperature: –", action: nil, keyEquivalent: "")
    var cpu: Double?
    var hot = false

    func applicationDidFinishLaunching(_ note: Notification) {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.requestAuthorization(options: [.alert, .sound]) { _, error in
            if let error { NSLog("Mstats: notifications: \(error.localizedDescription)") }
        }
        let menu = NSMenu()
        menu.delegate = self
        menu.addItem(tempItem)
        menu.addItem(.separator())
        loginItem.target = self
        menu.addItem(loginItem)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit Mstats", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        item.menu = menu
        refresh()
        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in self?.refresh() }
        timer.tolerance = 0.3
        RunLoop.main.add(timer, forMode: .common)   // keeps updating while the menu is open
    }

    func refresh() {
        if let now = cpuTicks() {
            if let last, now.total > last.total {
                cpu = Double(now.busy - last.busy) / Double(now.total - last.total)
            }
            last = now
        }
        let temp = cpuTemp()
        if let temp {
            if !hot, temp >= hotAt {
                hot = true
                notifyHot(temp)
            } else if hot, temp < hotAt - 10 {
                hot = false
            }
        }
        tempItem.title = "CPU temperature: \(degrees(temp))"
        // A red thermometer needs a picture with its own colours, so the text follows the menu bar's light or dark look itself.
        let dark = item.button?.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        item.button?.image = render([("CPU", percent(cpu)), ("RAM", percent(ramUsage()))], hot: hot, textColor: dark ? .white : .black)
    }

    /// One notification each time the CPU becomes too hot.
    func notifyHot(_ temp: Double) {
        let content = UNMutableNotificationContent()
        content.title = "Mac is running hot"
        content.body = "CPU at \(degrees(temp))C."
        content.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "hot", content: content, trigger: nil)) { error in
            if let error { NSLog("Mstats: notification: \(error.localizedDescription)") }
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }

    func menuWillOpen(_ menu: NSMenu) {
        loginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off
    }

    @objc func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            else { try SMAppService.mainApp.register() }
        } catch {
            NSLog("Mstats: launch at login: \(error.localizedDescription)")
        }
    }
}

// `Mstats --login on|off` sets launch at login without opening the menu.
if let i = CommandLine.arguments.firstIndex(of: "--login") {
    let on = CommandLine.arguments.dropFirst(i + 1).first != "off"
    do {
        if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
    } catch {
        print("error: \(error.localizedDescription)")
    }
    print("launch at login: \(SMAppService.mainApp.status == .enabled ? "enabled" : "not enabled (status \(SMAppService.mainApp.status.rawValue))")")
    exit(SMAppService.mainApp.status == .enabled ? 0 : 1)
}

// `Mstats --dump [file.png]` prints one reading and optionally saves the menu bar picture; used to check a build.
if CommandLine.arguments.contains("--dump") {
    let first = cpuTicks()
    Thread.sleep(forTimeInterval: 1)
    var cpu: Double?
    if let first, let now = cpuTicks(), now.total > first.total {
        cpu = Double(now.busy - first.busy) / Double(now.total - first.total)
    }
    let items = [("CPU", percent(cpu)), ("RAM", percent(ramUsage()))]
    let temp = cpuTemp()
    let hot = (temp ?? 0) >= hotAt
    print((items + [("TEMP", degrees(temp) + (hot ? " hot" : ""))]).map { "\($0.0) \($0.1)" }.joined(separator: "  "))
    if let path = CommandLine.arguments.last, path.hasSuffix(".png") {
        let image = render(items, hot: hot)
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(image.size.width * 4), pixelsHigh: Int(image.size.height * 4),
                                   bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        rep.size = image.size
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor.white.setFill()
        NSRect(origin: .zero, size: image.size).fill()
        image.draw(at: .zero, from: .zero, operation: .sourceOver, fraction: 1)
        NSGraphicsContext.current = nil
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
