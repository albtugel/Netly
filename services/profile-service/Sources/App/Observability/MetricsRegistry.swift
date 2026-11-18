import Foundation

/// In-process metrics in the Prometheus text exposition format (version 0.0.4), served by `GET /metrics`.
/// Counters and the request duration histogram live in memory, so they restart from zero with the process.
final class MetricsRegistry: @unchecked Sendable {
    static let contentType = "text/plain; version=0.0.4; charset=utf-8"
    /// Upper bounds of the `http_request_duration_seconds` buckets; `+Inf` is added when rendering.
    static let durationBuckets: [Double] = [0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5]

    typealias Labels = [String: String]

    private struct Series: Hashable {
        let name: String
        let labels: [String]  // flattened `name, value` pairs sorted by name, so equal label sets are equal keys
    }

    private struct Histogram {
        var bucketCounts = [Int](repeating: 0, count: MetricsRegistry.durationBuckets.count)
        var sum = 0.0
        var count = 0
    }

    private let lock = NSLock()
    private let startTime: Date
    private var counterHelp: [String: String] = [:]
    private var counters: [Series: Int] = [:]
    private var durations: [Series: Histogram] = [:]

    init(startTime: Date = Date()) {
        self.startTime = startTime
    }

    func increment(_ name: String, help: String, labels: Labels) {
        lock.withLock {
            counterHelp[name] = help
            counters[Self.series(name, labels), default: 0] += 1
        }
    }

    /// Counts the request and adds its duration to the histogram of its method and route.
    func recordRequest(method: String, route: String, status: Int, seconds: Double) {
        increment(
            "http_requests_total",
            help: "HTTP requests handled, by method, route template and status.",
            labels: ["method": method, "route": route, "status": String(status)]
        )
        lock.withLock {
            let key = Self.series("http_request_duration_seconds", ["method": method, "route": route])
            var histogram = durations[key, default: Histogram()]
            for (index, bound) in Self.durationBuckets.enumerated() where seconds <= bound {
                histogram.bucketCounts[index] += 1
            }
            histogram.sum += seconds
            histogram.count += 1
            durations[key] = histogram
        }
    }

    func render() -> String {
        lock.withLock {
            var lines: [String] = []
            for name in counterHelp.keys.sorted() {
                lines.append("# HELP \(name) \(counterHelp[name]!)")
                lines.append("# TYPE \(name) counter")
                for (series, value) in counters.filter({ $0.key.name == name }).sorted(by: { $0.key.labels.lexicographicallyPrecedes($1.key.labels) }) {
                    lines.append("\(name)\(Self.labelText(series.labels)) \(value)")
                }
            }

            let duration = "http_request_duration_seconds"
            if !durations.isEmpty {
                lines.append("# HELP \(duration) HTTP request duration in seconds, by method and route template.")
                lines.append("# TYPE \(duration) histogram")
            }
            for (series, histogram) in durations.sorted(by: { $0.key.labels.lexicographicallyPrecedes($1.key.labels) }) {
                // A value is counted in every bucket whose bound it fits under, which makes the buckets cumulative.
                for (bound, count) in zip(Self.durationBuckets, histogram.bucketCounts) {
                    lines.append("\(duration)_bucket\(Self.labelText(series.labels, extra: ("le", Self.number(bound)))) \(count)")
                }
                lines.append("\(duration)_bucket\(Self.labelText(series.labels, extra: ("le", "+Inf"))) \(histogram.count)")
                lines.append("\(duration)_sum\(Self.labelText(series.labels)) \(Self.number(histogram.sum))")
                lines.append("\(duration)_count\(Self.labelText(series.labels)) \(histogram.count)")
            }

            lines.append("# HELP process_start_time_seconds Start time of the process, seconds since the Unix epoch.")
            lines.append("# TYPE process_start_time_seconds gauge")
            lines.append("process_start_time_seconds \(Self.number(startTime.timeIntervalSince1970))")
            return lines.joined(separator: "\n") + "\n"
        }
    }

    private static func series(_ name: String, _ labels: Labels) -> Series {
        Series(name: name, labels: labels.sorted { $0.key < $1.key }.flatMap { [$0.key, $0.value] })
    }

    private static func labelText(_ flattened: [String], extra: (String, String)? = nil) -> String {
        var pairs = stride(from: 0, to: flattened.count, by: 2).map { (flattened[$0], flattened[$0 + 1]) }
        if let extra { pairs.append(extra) }
        guard !pairs.isEmpty else { return "" }
        return "{" + pairs.map { "\($0.0)=\"\(escaped($0.1))\"" }.joined(separator: ",") + "}"
    }

    /// `1` instead of `1.0`; everything else as Swift prints it, which Prometheus parses.
    private static func number(_ value: Double) -> String {
        value == value.rounded() && abs(value) < 1e15 ? String(Int(value)) : "\(value)"
    }

    /// Label values escape backslash, double quote and newline.
    static func escaped(_ value: String) -> String {
        value.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
    }
}
