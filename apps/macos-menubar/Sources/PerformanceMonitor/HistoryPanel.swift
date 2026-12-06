import AppKit
import SwiftUI

extension MonitorModel.Metric {
    var title: String {
        switch self {
        case .download: return "▼ DL"
        case .upload: return "▲ UL"
        case .cpu: return "CPU"
        case .memory: return "MEM"
        case .swap: return "SWAP"
        case .diskRead: return "DISK R"
        case .diskWrite: return "DISK W"
        case .diskSpace: return "DISK SPACE"
        }
    }

    /// Light/dark pairs from the reference categorical palette (dataviz).
    var color: Color {
        switch self {
        case .download: return dynamicColor(light: "#257de0", dark: "#338ced")
        case .upload: return dynamicColor(light: "#f47230", dark: "#e76624")
        case .cpu: return dynamicColor(light: "#00b894", dark: "#00a888")
        case .memory: return dynamicColor(light: "#ee7fac", dark: "#e24d8b")
        case .swap: return dynamicColor(light: "#6a4ce2", dark: "#9887ef")
        case .diskRead: return dynamicColor(light: "#008a17", dark: "#0aac23")
        case .diskWrite: return dynamicColor(light: "#f2a600", dark: "#d28e05")
        case .diskSpace: return dynamicColor(light: "#666666", dark: "#9c9c9c")
        }
    }

    /// Percentage metrics use a fixed 0–100 scale; rates scale to the window maximum.
    var isPercent: Bool {
        switch self {
        case .download, .upload, .diskRead, .diskWrite: return false
        default: return true
        }
    }
}

private func dynamicColor(light: String, dark: String) -> Color {
    Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(hex: dark)
            : NSColor(hex: light)
    })
}

private extension NSColor {
    convenience init(hex: String) {
        let value = UInt32(hex.dropFirst(), radix: 16) ?? 0
        self.init(
            srgbRed: CGFloat((value >> 16) & 0xff) / 255,
            green: CGFloat((value >> 8) & 0xff) / 255,
            blue: CGFloat(value & 0xff) / 255,
            alpha: 1
        )
    }
}

struct HistoryPanel: View {
    @ObservedObject var model: MonitorModel
    let onQuit: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("PerformanceMonitor · \(windowLabel)")
                .font(.headline)
            ForEach(MonitorModel.Metric.allCases, id: \.self) { metric in
                MetricRow(model: model, metric: metric)
            }
            HStack {
                Text("-\(windowLabel)")
                Spacer()
                Text("now")
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
            .padding(.leading, 120)
            HStack {
                Spacer()
                Button("Quit", action: onQuit)
            }
        }
        .padding(12)
        .frame(width: 420)
    }

    private var windowLabel: String {
        let seconds = model.histories[0].count
        if seconds < 60 { return "\(seconds)s" }
        if seconds < 3_600 { return "\(seconds / 60)m" }
        return String(format: "%.0fh", Double(seconds) / 3_600)
    }
}

private struct MetricRow: View {
    @ObservedObject var model: MonitorModel
    let metric: MonitorModel.Metric

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(metric.title)
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundStyle(metric.color)
                Text(currentValue)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.primary)
            }
            .frame(width: 112, alignment: .leading)

            WaveformCanvas(history: model.histories[metric.rawValue],
                           color: metric.color,
                           fixedScale: metric.isPercent ? 100 : nil)
                .frame(height: 34)
        }
    }

    private var currentValue: String {
        let snapshot = model.snapshot
        switch metric {
        case .download: return formatRate(snapshot.rx_bytes_per_sec)
        case .upload: return formatRate(snapshot.tx_bytes_per_sec)
        case .cpu: return String(format: "%.0f%%", snapshot.cpu_percent)
        case .memory: return String(format: "%.1f%%", snapshot.memory_percent)
        case .swap: return String(format: "%.0f%%", snapshot.swap_percent)
        case .diskRead: return formatRate(snapshot.disk_read_bytes_per_sec)
        case .diskWrite: return formatRate(snapshot.disk_write_bytes_per_sec)
        case .diskSpace:
            let percent = String(format: "%.0f%%", snapshot.disk_used_percent)
            return "\(percent) · \(formatBytes(snapshot.disk_used_bytes))/\(formatBytes(snapshot.disk_total_bytes))"
        }
    }
}

private struct WaveformCanvas: View {
    let history: RingBuffer
    let color: Color
    /// Fixed upper bound for percentage metrics; nil scales to the window maximum.
    let fixedScale: Double?

    var body: some View {
        Canvas { context, size in
            let baseline = Path { path in
                path.move(to: CGPoint(x: 0, y: size.height - 0.5))
                path.addLine(to: CGPoint(x: size.width, y: size.height - 0.5))
            }
            context.stroke(baseline, with: .color(.secondary.opacity(0.4)), lineWidth: 0.5)

            let values = waveformColumns(history, columns: Int(size.width))
            guard values.count > 1 else { return }
            let scale = fixedScale ?? (history.maximum * 1.1 + 1)

            var line = Path()
            for (i, value) in values.enumerated() {
                let x = CGFloat(i) * size.width / CGFloat(values.count - 1)
                let normalised = min(max(value / scale, 0), 1)
                let y = size.height * (1 - CGFloat(normalised))
                if i == 0 {
                    line.move(to: CGPoint(x: x, y: y))
                } else {
                    line.addLine(to: CGPoint(x: x, y: y))
                }
            }
            var fill = line
            fill.addLine(to: CGPoint(x: size.width, y: size.height))
            fill.addLine(to: CGPoint(x: 0, y: size.height))
            fill.closeSubpath()
            context.fill(fill, with: .color(color.opacity(0.18)))
            context.stroke(line, with: .color(color), lineWidth: 0.8)
        }
    }
}

private func formatRate(_ bytesPerSecond: UInt64) -> String {
    let value = Double(bytesPerSecond)
    if value >= 1_073_741_824 { return String(format: "%.1f GB/s", value / 1_073_741_824) }
    if value >= 1_048_576 { return String(format: "%.1f MB/s", value / 1_048_576) }
    if value >= 1_024 { return String(format: "%.0f KB/s", value / 1_024) }
    return "\(bytesPerSecond) B/s"
}

private func formatBytes(_ bytes: UInt64) -> String {
    let value = Double(bytes)
    if value >= 1_099_511_627_776 { return String(format: "%.1fT", value / 1_099_511_627_776) }
    if value >= 1_073_741_824 { return String(format: "%.0fG", value / 1_073_741_824) }
    if value >= 1_048_576 { return String(format: "%.0fM", value / 1_048_576) }
    return String(format: "%.0fK", value / 1_024)
}
