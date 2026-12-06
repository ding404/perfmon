import Foundation
import SwiftUI
import PerfmonFFI

@MainActor
final class MonitorModel: ObservableObject {
    /// One entry per waveform row, in display order.
    enum Metric: Int, CaseIterable {
        case download, upload, cpu, memory, swap, diskRead, diskWrite, diskSpace
    }

    /// 24 hours at the 1 Hz sampling rate.
    static let historyCapacity = 86_400

    @Published var snapshot = PerfmonSnapshot()
    @Published private(set) var histories = Array(
        repeating: RingBuffer(capacity: MonitorModel.historyCapacity),
        count: Metric.allCases.count
    )
    var onUpdate: (() -> Void)?

    private var handle: OpaquePointer?
    private var timer: Timer?

    init() {
        handle = perfmon_create()
        timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.sample()
            }
        }
        sample()
    }

    deinit {
        timer?.invalidate()
        if let handle {
            perfmon_destroy(handle)
        }
    }

    func sample() {
        guard let handle else { return }
        var next = PerfmonSnapshot()
        guard perfmon_sample(handle, &next) != 0 else { return }
        record(next)
        snapshot = next
        onUpdate?()
    }

    private func record(_ sample: PerfmonSnapshot) {
        let values: [Double] = [
            Double(sample.rx_bytes_per_sec),
            Double(sample.tx_bytes_per_sec),
            sample.cpu_percent,
            sample.memory_percent,
            sample.swap_percent,
            Double(sample.disk_read_bytes_per_sec),
            Double(sample.disk_write_bytes_per_sec),
            sample.disk_used_percent,
        ]
        for (index, value) in values.enumerated() {
            histories[index].append(value)
        }
    }

    var statusText: String {
        guard snapshot.valid != 0 else { return "perfmon" }
        return String(format: "CPU %.0f%%", snapshot.cpu_percent)
    }
}

@MainActor
final class PerformanceMonitorDelegate: NSObject, NSApplicationDelegate {
    private let statusWidth: CGFloat = 500
    private var statusItem: NSStatusItem?
    private var model: MonitorModel?
    private var popover: NSPopover?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let model = MonitorModel()
        model.onUpdate = { [weak self] in
            self?.updateStatusItem()
        }
        self.model = model

        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = NSHostingController(
            rootView: HistoryPanel(model: model, onQuit: { NSApplication.shared.terminate(nil) })
        )
        self.popover = popover

        let statusItem = NSStatusBar.system.statusItem(withLength: statusWidth)
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(statusItemClicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        self.statusItem = statusItem
        updateStatusItem()
    }

    /// Left click toggles the history panel; right click shows the Quit menu.
    @objc private func statusItemClicked(_ sender: NSStatusBarButton) {
        if let event = NSApp.currentEvent, event.type == .rightMouseUp {
            NSMenu.popUpContextMenu(makeMenu(), with: event, for: sender)
            return
        }
        guard let popover, let button = statusItem?.button else { return }
        if popover.isShown {
            popover.performClose(nil)
        } else {
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
        }
    }

    private func updateStatusItem() {
        guard let button = statusItem?.button, let snapshot = model?.snapshot else { return }
        let menuBarPointSize = NSFont.menuBarFont(ofSize: 0).pointSize
        button.font = NSFont.monospacedSystemFont(ofSize: menuBarPointSize, weight: .regular)
        button.alignment = .left
        button.cell?.wraps = false
        button.cell?.isScrollable = true
        button.cell?.lineBreakMode = .byClipping
        button.cell?.truncatesLastVisibleLine = false
        let font = button.font ?? NSFont.systemFont(ofSize: 13)
        let summary = attributedSummary(for: snapshot, font: font)
        button.attributedTitle = summary
    }

    private func makeMenu() -> NSMenu {
        let menu = NSMenu()
        let quit = NSMenuItem(title: "Quit", action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
        return menu
    }

    @objc private func quit() {
        NSApplication.shared.terminate(nil)
    }

    private func attributedSummary(for snapshot: PerfmonSnapshot, font: NSFont) -> NSAttributedString {
        let result = NSMutableAttributedString()
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.labelColor,
        ]

        appendSymbol("cpu", to: result, font: font)
        appendText(fixed(percentage(snapshot.cpu_percent), width: 4) + "\u{00A0}", to: result, attributes: attributes)
        appendSymbol("memorychip", to: result, font: font)
        appendText(fixed(percentage(snapshot.memory_percent), width: 4) + "\u{00A0}", to: result, attributes: attributes)
        appendSymbol("arrow.triangle.2.circlepath", to: result, font: font)
        appendText(fixed(percentage(snapshot.swap_percent), width: 4) + "\u{00A0}", to: result, attributes: attributes)
        appendSymbol("wifi", to: result, font: font)
        appendText("↓" + fixed(compactNetworkSpeed(snapshot.rx_bytes_per_sec), width: 6) + " ↑" + fixed(compactNetworkSpeed(snapshot.tx_bytes_per_sec), width: 6) + "\u{00A0}", to: result, attributes: attributes)
        appendSymbol("internaldrive", to: result, font: font)
        appendText(fixed(compactCapacity(snapshot.disk_available_bytes), width: 5) + " " + fixed(compactDiskSpeed(snapshot.disk_read_bytes_per_sec), width: 6) + "/" + fixed(compactDiskSpeed(snapshot.disk_write_bytes_per_sec), width: 6), to: result, attributes: attributes)
        return result
    }

    private func appendSymbol(_ name: String, to result: NSMutableAttributedString, font: NSFont) {
        let image = NSImage(systemSymbolName: name, accessibilityDescription: name)
            ?? NSImage(systemSymbolName: "circle", accessibilityDescription: nil)
        guard let image else { return }
        let symbolPointSize = font.pointSize * 1.2
        let configuration = NSImage.SymbolConfiguration(pointSize: symbolPointSize, weight: .regular)
        let configuredImage = image.withSymbolConfiguration(configuration) ?? image
        let attachment = NSTextAttachment()
        attachment.image = configuredImage
        attachment.bounds = NSRect(x: 0, y: -2, width: symbolPointSize, height: symbolPointSize)
        result.append(NSAttributedString(attachment: attachment))
    }

    private func appendText(_ text: String, to result: NSMutableAttributedString, attributes: [NSAttributedString.Key: Any]) {
        result.append(NSAttributedString(string: text, attributes: attributes))
    }

    private func compactNetworkSpeed(_ bytes: UInt64) -> String {
        let kilobytes = Double(bytes) / 1_024.0
        if bytes >= 1_073_741_824 { return String(format: "%.1fG", Double(bytes) / 1_073_741_824.0) }
        if bytes >= 1_048_576 { return String(format: "%.1fM", Double(bytes) / 1_048_576.0) }
        if bytes >= 102_400 { return String(format: "%.0fK", kilobytes) }
        return String(format: "%.2fK", kilobytes)
    }

    private func compactDiskSpeed(_ bytes: UInt64) -> String {
        let megabytes = Double(bytes) / 1_048_576.0
        if bytes >= 1_099_511_627_776 { return String(format: "%.1fT", Double(bytes) / 1_099_511_627_776.0) }
        if bytes >= 1_073_741_824 { return String(format: "%.1fG", Double(bytes) / 1_073_741_824.0) }
        if bytes >= 104_857_600 { return String(format: "%.0fM", megabytes) }
        return String(format: "%.2fM", megabytes)
    }

    private func compactCapacity(_ bytes: UInt64) -> String {
        if bytes >= 1_099_511_627_776 { return String(format: "%.0fT", Double(bytes) / 1_099_511_627_776.0) }
        if bytes >= 1_073_741_824 { return String(format: "%.0fG", Double(bytes) / 1_073_741_824.0) }
        if bytes >= 1_048_576 { return String(format: "%.0fM", Double(bytes) / 1_048_576.0) }
        if bytes >= 1_024 { return String(format: "%.0fK", Double(bytes) / 1_024.0) }
        return "\(bytes)B"
    }

    private func percentage(_ value: Double) -> String { String(format: "%.0f%%", value) }

    private func fixed(_ value: String, width: Int) -> String {
        if value.count >= width { return String(value.prefix(width)) }
        return String(repeating: "\u{00A0}", count: width - value.count) + value
    }
}

@main
struct PerformanceMonitorApp {
    @MainActor
    static func main() {
        let application = NSApplication.shared
        let delegate = PerformanceMonitorDelegate()
        application.delegate = delegate
        application.setActivationPolicy(.accessory)
        application.run()
    }
}
