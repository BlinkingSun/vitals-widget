// Vitals — a small floating desktop "widget" for macOS that shows live
// CPU / GPU / RAM / SSD usage and temperatures in a single square panel.
//
// Built for Apple Silicon (M-series). Data sources:
//   • CPU usage   — host_processor_info (Mach)
//   • RAM usage   — host_statistics64 (Mach)
//   • SSD usage   — URLResourceValues / statfs on "/"
//   • GPU usage   — IOAccelerator "PerformanceStatistics" → Device Utilization %
//   • Temps       — IOHID thermal sensors ("PMU tdie*" die zones, "NAND" for SSD)
//
// No Xcode project / app-extension needed: compiled with swiftc, ad-hoc signed.

import SwiftUI
import AppKit
import IOKit

// MARK: - Color helpers ------------------------------------------------------

enum Threshold {
    /// Green below `warn`, yellow up to `crit`, red at/above `crit`.
    static func color(_ v: Double, warn: Double, crit: Double) -> Color {
        if v >= crit { return Color(red: 0.95, green: 0.26, blue: 0.21) }   // red
        if v >= warn { return Color(red: 0.98, green: 0.75, blue: 0.18) }   // yellow
        return Color(red: 0.30, green: 0.85, blue: 0.39)                    // green
    }
}

// MARK: - Stats model --------------------------------------------------------

final class Stats: ObservableObject {
    // Live values
    @Published var cpu: Double = 0          // 0…1
    @Published var gpu: Double = 0          // 0…1
    @Published var ramFrac: Double = 0      // 0…1
    @Published var diskFrac: Double = 0     // 0…1 (used fraction)

    @Published var ramUsed: Double = 0      // bytes
    @Published var ramTotal: Double = 0
    @Published var diskFree: Double = 0
    @Published var diskTotal: Double = 0

    @Published var cpuTemp: Double = 0      // °C
    @Published var gpuTemp: Double = 0
    @Published var ssdTemp: Double? = nil
    @Published var battTemp: Double? = nil

    // History (0…1) for sparklines
    @Published var cpuHist: [Double] = []
    @Published var gpuHist: [Double] = []
    @Published var ramHist: [Double] = []
    private let histLen = 48

    private var timer: Timer?
    private var prevCPU: (user: Double, sys: Double, idle: Double, nice: Double)?
    private var hidClient: AnyObject?

    init() {
        setupHID()
        sample()
        timer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            self?.sample()
        }
    }

    private func push(_ arr: inout [Double], _ v: Double) {
        arr.append(v)
        if arr.count > histLen { arr.removeFirst(arr.count - histLen) }
    }

    private func sample() {
        let c = cpuUsage()
        let g = gpuUsage()
        sampleMemory()
        sampleDisk()
        sampleTemps()
        cpu = c
        gpu = g
        push(&cpuHist, c)
        push(&gpuHist, g)
        push(&ramHist, ramFrac)
    }

    // MARK: CPU
    private func cpuUsage() -> Double {
        var count: natural_t = 0
        var info: processor_info_array_t?
        var infoCount: mach_msg_type_number_t = 0
        let r = host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO,
                                    &count, &info, &infoCount)
        guard r == KERN_SUCCESS, let info = info else { return cpu }
        defer {
            let size = vm_size_t(infoCount) * vm_size_t(MemoryLayout<integer_t>.stride)
            vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: Int(bitPattern: info))), size)
        }
        var user = 0.0, sys = 0.0, idle = 0.0, nice = 0.0
        let states = Int(CPU_STATE_MAX)
        for cpuIdx in 0..<Int(count) {
            let base = cpuIdx * states
            user += Double(info[base + Int(CPU_STATE_USER)])
            sys  += Double(info[base + Int(CPU_STATE_SYSTEM)])
            idle += Double(info[base + Int(CPU_STATE_IDLE)])
            nice += Double(info[base + Int(CPU_STATE_NICE)])
        }
        defer { prevCPU = (user, sys, idle, nice) }
        guard let p = prevCPU else { return 0 }
        let dUser = user - p.user, dSys = sys - p.sys
        let dIdle = idle - p.idle, dNice = nice - p.nice
        let busy = dUser + dSys + dNice
        let total = busy + dIdle
        guard total > 0 else { return cpu }
        return max(0, min(1, busy / total))
    }

    // MARK: GPU
    private func gpuUsage() -> Double {
        var iter: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault,
                                           IOServiceMatching("IOAccelerator"),
                                           &iter) == KERN_SUCCESS else { return gpu }
        defer { IOObjectRelease(iter) }
        var best = 0.0
        var svc = IOIteratorNext(iter)
        while svc != 0 {
            if let props = IORegistryEntryCreateCFProperty(svc, "PerformanceStatistics" as CFString,
                                                           kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? [String: Any],
               let n = props["Device Utilization %"] as? NSNumber {
                best = max(best, n.doubleValue)
            }
            IOObjectRelease(svc)
            svc = IOIteratorNext(iter)
        }
        return max(0, min(1, best / 100.0))
    }

    // MARK: Memory
    private func sampleMemory() {
        var s = vm_statistics64_data_t()
        var cnt = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
        let r = withUnsafeMutablePointer(to: &s) { p -> kern_return_t in
            p.withMemoryRebound(to: integer_t.self, capacity: Int(cnt)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &cnt)
            }
        }
        guard r == KERN_SUCCESS else { return }
        let page = Double(vm_kernel_page_size)
        let used = (Double(s.active_count) + Double(s.wire_count) + Double(s.compressor_page_count)) * page
        let total = Double(ProcessInfo.processInfo.physicalMemory)
        ramUsed = used
        ramTotal = total
        ramFrac = total > 0 ? max(0, min(1, used / total)) : 0
    }

    // MARK: Disk
    private func sampleDisk() {
        let url = URL(fileURLWithPath: "/")
        guard let v = try? url.resourceValues(forKeys: [.volumeTotalCapacityKey,
                                                        .volumeAvailableCapacityForImportantUsageKey]),
              let total = v.volumeTotalCapacity else { return }
        let free = Double(v.volumeAvailableCapacityForImportantUsage ?? 0)
        diskTotal = Double(total)
        diskFree = free
        let used = Double(total) - free
        diskFrac = total > 0 ? max(0, min(1, used / Double(total))) : 0
    }

    // MARK: Temperatures (IOHID)
    private func setupHID() {
        guard let client = IOHIDEventSystemClientCreate(kCFAllocatorDefault)?.takeRetainedValue() else { return }
        let match: [String: Int] = ["PrimaryUsagePage": 0xff00, "PrimaryUsage": 5]
        IOHIDEventSystemClientSetMatching(client, match as CFDictionary)
        hidClient = client
    }

    private func sampleTemps() {
        guard let client = hidClient,
              let services = IOHIDEventSystemClientCopyServices(client)?.takeRetainedValue() as? [AnyObject]
        else { return }
        let kTemperature: Int64 = 15
        let field = Int32(15 << 16)
        var die: [Double] = []
        var nand: Double?
        var batt: Double?
        for svc in services {
            guard let name = IOHIDServiceClientCopyProperty(svc, "Product" as CFString)?
                    .takeRetainedValue() as? String,
                  let ev = IOHIDServiceClientCopyEvent(svc, kTemperature, 0, 0)?.takeRetainedValue()
            else { continue }
            let v = IOHIDEventGetFloatValue(ev, field)
            guard v.isFinite, v > 0, v < 150 else { continue }
            let lower = name.lowercased()
            if lower.contains("tdie") { die.append(v) }
            else if lower.contains("nand") { nand = max(nand ?? 0, v) }
            else if lower.contains("battery") { batt = max(batt ?? 0, v) }
        }
        if !die.isEmpty {
            cpuTemp = die.reduce(0, +) / Double(die.count)
            gpuTemp = die.max() ?? cpuTemp
        }
        ssdTemp = nand
        battTemp = batt
    }
}

// MARK: - Formatting ---------------------------------------------------------

func fmtGB(_ bytes: Double) -> String {
    let gb = bytes / 1_000_000_000
    if gb >= 1000 { return String(format: "%.2fTB", gb / 1000) }
    return String(format: "%.0fGB", gb)
}

// MARK: - Small views --------------------------------------------------------

struct Ring: View {
    let fraction: Double
    let color: Color
    var line: CGFloat = 6
    var body: some View {
        ZStack {
            Circle().stroke(Color.primary.opacity(0.12), lineWidth: line)
            Circle()
                .trim(from: 0, to: max(0.001, min(1, fraction)))
                .stroke(color, style: StrokeStyle(lineWidth: line, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(.easeOut(duration: 0.4), value: fraction)
        }
    }
}

struct Sparkline: View {
    let data: [Double]          // 0…1
    let color: Color
    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width, h = geo.size.height
            ZStack {
                if data.count > 1 {
                    let pts = data.enumerated().map { i, v in
                        CGPoint(x: w * CGFloat(i) / CGFloat(data.count - 1),
                                y: h - CGFloat(max(0, min(1, v))) * h)
                    }
                    // soft fill under the line
                    Path { p in
                        p.move(to: CGPoint(x: 0, y: h))
                        p.addLine(to: pts[0])
                        pts.dropFirst().forEach { p.addLine(to: $0) }
                        p.addLine(to: CGPoint(x: w, y: h))
                        p.closeSubpath()
                    }.fill(color.opacity(0.18))
                    Path { p in
                        p.move(to: pts[0])
                        pts.dropFirst().forEach { p.addLine(to: $0) }
                    }.stroke(color, style: StrokeStyle(lineWidth: 1.3, lineJoin: .round))
                }
            }
        }
    }
}

struct RingMetric: View {
    let title: String
    let frac: Double
    let temp: Double?
    let history: [Double]
    let warn: Double
    let crit: Double
    let tempWarn: Double
    let tempCrit: Double

    var body: some View {
        let usageColor = Threshold.color(frac, warn: warn, crit: crit)
        VStack(spacing: 3) {
            ZStack {
                Ring(fraction: frac, color: usageColor)
                VStack(spacing: -1) {
                    Text("\(Int((frac * 100).rounded()))%")
                        .font(.system(size: 15, weight: .bold, design: .rounded))
                    if let t = temp {
                        Text("\(Int(t.rounded()))°")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(Threshold.color(t, warn: tempWarn, crit: tempCrit))
                    }
                }
            }
            .frame(width: 54, height: 54)
            Text(title)
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(.secondary)
            Sparkline(data: history, color: usageColor)
                .frame(height: 13)
        }
    }
}

struct BarMetric: View {
    let title: String
    let frac: Double
    let detail: String
    let warn: Double
    let crit: Double
    var body: some View {
        let color = Threshold.color(frac, warn: warn, crit: crit)
        VStack(spacing: 2) {
            HStack {
                Text(title).font(.system(size: 9, weight: .semibold))
                Spacer()
                Text(detail).font(.system(size: 9)).foregroundStyle(.secondary)
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.12))
                    Capsule().fill(color)
                        .frame(width: max(2, geo.size.width * CGFloat(max(0, min(1, frac)))))
                        .animation(.easeOut(duration: 0.4), value: frac)
                }
            }
            .frame(height: 6)
        }
    }
}

// MARK: - Root widget view ---------------------------------------------------

struct WidgetView: View {
    @ObservedObject var stats: Stats
    @ObservedObject var app: AppState

    // Match macOS's standard small desktop widget so Vitals lines up with the
    // system widgets next to it. The system widget is a 180×180 pt window whose
    // visible rounded panel is inset ~5 pt (≈170 pt) with a ~26 pt corner radius.
    private let windowSize: CGFloat = 180     // footprint (matches the desktop grid)
    private let panelMargin: CGFloat = 8      // inset → visible panel 164 pt (matches system widgets)
    private let panelRadius: CGFloat = 24

    var body: some View {
        VStack(spacing: 9) {
            HStack(alignment: .top, spacing: 14) {
                RingMetric(title: "CPU", frac: stats.cpu, temp: stats.cpuTemp,
                           history: stats.cpuHist, warn: 0.60, crit: 0.85,
                           tempWarn: 75, tempCrit: 95)
                RingMetric(title: "GPU", frac: stats.gpu, temp: stats.gpuTemp,
                           history: stats.gpuHist, warn: 0.60, crit: 0.85,
                           tempWarn: 75, tempCrit: 95)
            }
            BarMetric(title: "RAM", frac: stats.ramFrac,
                      detail: "\(fmtGB(stats.ramUsed)) / \(fmtGB(stats.ramTotal))",
                      warn: 0.70, crit: 0.90)
            BarMetric(title: "SSD", frac: stats.diskFrac,
                      detail: "\(fmtGB(stats.diskFree)) free",
                      warn: 0.80, crit: 0.92)

            if app.expanded {
                Divider().opacity(0.4)
                DetailView(stats: stats)
            }
        }
        .padding(10)
        .frame(width: windowSize - 2 * panelMargin,
               height: app.expanded ? nil : windowSize - 2 * panelMargin)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: panelRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: panelRadius, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.10), lineWidth: 1)
        )
        .contentShape(RoundedRectangle(cornerRadius: panelRadius, style: .continuous))
        .padding(panelMargin)
        .onTapGesture { app.toggleExpand() }
        .gesture(
            DragGesture(minimumDistance: 4)
                .onChanged { _ in
                    // Track the absolute mouse position in screen coordinates.
                    // Using NSEvent.mouseLocation (not SwiftUI's window-relative
                    // .global space) avoids a feedback loop: the window's own
                    // coordinate frame moves as we drag it, which would make
                    // delta-based tracking oscillate (shake) and feel sluggish.
                    app.dragToMouse()
                }
                .onEnded { _ in app.endDrag() }
        )
        .contextMenu {
            Button(app.expanded ? "Collapse" : "Expand") { app.toggleExpand() }
            Toggle("Launch at Login", isOn: Binding(
                get: { app.launchAtLogin },
                set: { app.setLaunchAtLogin($0) }))
            Divider()
            Button("Quit Vitals") { NSApp.terminate(nil) }
        }
    }
}

struct DetailRow: View {
    let label: String
    let value: String
    var color: Color = .primary
    var body: some View {
        HStack {
            Text(label).font(.system(size: 9)).foregroundStyle(.secondary)
            Spacer()
            Text(value).font(.system(size: 9, weight: .medium)).foregroundStyle(color)
        }
    }
}

struct DetailView: View {
    @ObservedObject var stats: Stats
    var body: some View {
        VStack(spacing: 4) {
            DetailRow(label: "CPU load", value: "\(Int((stats.cpu*100).rounded()))%")
            DetailRow(label: "GPU load", value: "\(Int((stats.gpu*100).rounded()))%")
            DetailRow(label: "SoC die (avg)", value: String(format: "%.1f°C", stats.cpuTemp),
                      color: Threshold.color(stats.cpuTemp, warn: 75, crit: 95))
            DetailRow(label: "SoC die (peak)", value: String(format: "%.1f°C", stats.gpuTemp),
                      color: Threshold.color(stats.gpuTemp, warn: 75, crit: 95))
            if let s = stats.ssdTemp {
                DetailRow(label: "SSD (NAND)", value: String(format: "%.1f°C", s))
            }
            if let b = stats.battTemp {
                DetailRow(label: "Battery", value: String(format: "%.1f°C", b))
            }
            Divider().opacity(0.3)
            DetailRow(label: "Memory used", value: "\(fmtGB(stats.ramUsed)) / \(fmtGB(stats.ramTotal))")
            DetailRow(label: "Disk free", value: "\(fmtGB(stats.diskFree)) / \(fmtGB(stats.diskTotal))")
            Sparkline(data: stats.ramHist, color: Threshold.color(stats.ramFrac, warn: 0.7, crit: 0.9))
                .frame(height: 16)
                .padding(.top, 2)
        }
    }
}

// MARK: - App / window glue --------------------------------------------------

final class AppState: ObservableObject {
    @Published var expanded = false
    @Published var launchAtLogin = false
    weak var window: NSPanel?
    weak var hosting: NSView?

    init() {
        launchAtLogin = isLaunchAgentInstalled()
    }

    func toggleExpand() {
        expanded.toggle()
        DispatchQueue.main.async { self.resizeToFit(animated: true) }
    }

    func resizeToFit(animated: Bool) {
        guard let w = window, let h = hosting else { return }
        let top = w.frame.maxY
        let size = h.fittingSize
        var f = w.frame
        f.size = size
        f.origin.y = top - size.height          // keep the top edge anchored
        w.setFrame(f, display: true, animate: animated)
    }

    // Offset from the window's bottom-left origin to the mouse at the moment the
    // drag began, captured in absolute screen coordinates. nil when not dragging.
    private var dragGrabOffset: CGSize?

    /// Move the window so it stays pinned under the cursor, using absolute screen
    /// coordinates (NSEvent.mouseLocation). This is immune to the feedback loop
    /// that delta-from-window-relative-translation tracking suffers from, so the
    /// drag is smooth and pixel-exact with no shaking.
    func dragToMouse() {
        guard let w = window else { return }
        let mouse = NSEvent.mouseLocation          // screen coords, bottom-left origin
        let origin = w.frame.origin
        if dragGrabOffset == nil {
            dragGrabOffset = CGSize(width: mouse.x - origin.x,
                                    height: mouse.y - origin.y)
        }
        guard let off = dragGrabOffset else { return }
        w.setFrameOrigin(NSPoint(x: (mouse.x - off.width).rounded(),
                                 y: (mouse.y - off.height).rounded()))
    }

    /// End a drag: clear the grab offset and persist the final position.
    func endDrag() {
        dragGrabOffset = nil
        window?.saveFrame(usingName: "VitalsWidgetFrame")
    }

    // Launch-at-login via a per-user LaunchAgent. This is independent of code
    // signing, so it works reliably for an ad-hoc-signed app, and it re-launches
    // the exact bundle (which restores its saved position automatically).
    private let agentLabel = "com.vitalswidget.mac"

    private var agentURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(agentLabel).plist")
    }

    func isLaunchAgentInstalled() -> Bool {
        FileManager.default.fileExists(atPath: agentURL.path)
    }

    func setLaunchAtLogin(_ on: Bool) {
        if on {
            guard let exe = Bundle.main.executablePath else { return }
            let plist: [String: Any] = [
                "Label": agentLabel,
                "ProgramArguments": [exe],
                "RunAtLoad": true,
                "ProcessType": "Interactive",
                "LimitLoadToSessionType": "Aqua",
            ]
            do {
                try FileManager.default.createDirectory(
                    at: agentURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true)
                let data = try PropertyListSerialization.data(
                    fromPropertyList: plist, format: .xml, options: 0)
                try data.write(to: agentURL)
            } catch {
                NSLog("Vitals: could not install LaunchAgent: \(error)")
            }
        } else {
            try? FileManager.default.removeItem(at: agentURL)
        }
        launchAtLogin = isLaunchAgentInstalled()
    }
}

final class WidgetPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    let stats = Stats()
    let appState = AppState()
    var panel: WidgetPanel?

    func applicationDidFinishLaunching(_ note: Notification) {
        let root = WidgetView(stats: stats, app: appState)
        let hosting = NSHostingView(rootView: root)
        hosting.setFrameSize(hosting.fittingSize)

        let panel = WidgetPanel(
            contentRect: NSRect(origin: .zero, size: hosting.fittingSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false)
        panel.contentView = hosting
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .normal              // not pinned on top — other windows can cover it
        panel.isFloatingPanel = false
        // .fullScreenNone keeps the widget off full-screen Spaces — without it a
        // nonactivating panel that joins all Spaces also floats over full-screen apps.
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenNone]
        panel.isMovableByWindowBackground = false   // we drag manually
        panel.hidesOnDeactivate = false

        appState.window = panel
        appState.hosting = hosting
        self.panel = panel

        // Restore saved position, else default to upper-right of the main screen.
        panel.setFrameAutosaveName("VitalsWidgetFrame")
        if panel.frame.origin == .zero, let screen = NSScreen.main {
            let vf = screen.visibleFrame
            let size = hosting.fittingSize
            panel.setFrameOrigin(NSPoint(x: vf.maxX - size.width - 20,
                                         y: vf.maxY - size.height - 20))
        }
        panel.orderFrontRegardless()

        // On the very first launch, enable auto-start at login so the widget
        // comes back after a reboot. The user can turn it off via right-click.
        let defaults = UserDefaults.standard
        if !defaults.bool(forKey: "VitalsDidConfigureLogin") {
            appState.setLaunchAtLogin(true)
            defaults.set(true, forKey: "VitalsDidConfigureLogin")
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ s: NSApplication) -> Bool { false }
}

// MARK: - Entry point --------------------------------------------------------

@main
enum Vitals {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)     // no Dock icon — it's a widget
        app.run()
    }
}
