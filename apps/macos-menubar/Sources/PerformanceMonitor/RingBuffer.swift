/// Fixed-capacity ring of samples. Index 0 is the oldest retained sample.
struct RingBuffer {
    let capacity: Int
    private var storage: [Double] = []
    private var head = 0

    init(capacity: Int) {
        self.capacity = capacity
        storage.reserveCapacity(capacity)
    }

    var count: Int { storage.count }

    mutating func append(_ value: Double) {
        if storage.count < capacity {
            storage.append(value)
        } else {
            storage[head] = value
            head = (head + 1) % capacity
        }
    }

    subscript(index: Int) -> Double {
        storage[(head + index) % storage.count]
    }

    /// Largest retained sample, or 0 when empty.
    var maximum: Double {
        storage.reduce(0, max)
    }
}

/// Downsample a history to `columns` points for drawing.
///
/// Each column takes the mean of the samples it covers, then a three-point
/// moving average smooths the result, matching `draw_waveform` in the TUI.
/// When fewer samples than columns are retained, the series is stretched to
/// fill the width (each column maps to one sample or a fraction of one).
func waveformColumns(_ history: RingBuffer, columns: Int) -> [Double] {
    let n = history.count
    guard n > 0, columns > 0 else { return [] }
    let cols = min(columns, n)
    var means = [Double](repeating: 0, count: cols)
    for c in 0..<cols {
        let start = c * n / cols
        let end = max((c + 1) * n / cols, start + 1)
        var sum = 0.0
        for i in start..<end { sum += history[i] }
        means[c] = sum / Double(end - start)
    }
    guard cols > 2 else { return means }
    var smoothed = means
    for c in 0..<cols {
        let prev = means[max(c - 1, 0)]
        let next = means[min(c + 1, cols - 1)]
        smoothed[c] = (prev + means[c] + next) / 3
    }
    return smoothed
}
