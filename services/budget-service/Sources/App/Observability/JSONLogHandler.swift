import Foundation
import Logging

/// The request id of the request being handled, so log lines written through a logger that does not belong to
/// the request (the summary cache's, for one) still carry it. Task-locals follow the request through `await`s and actors.
enum RequestLogContext {
    @TaskLocal static var requestID: String?
}

/// Writes every log line as one JSON object: `time`, `level`, `service`, `message`, `requestId` when known,
/// then the remaining metadata as string fields, sorted by key.
struct JSONLogHandler: LogHandler {
    /// Metadata keys the frameworks use for the request id; they are reported as `requestId`.
    static let frameworkRequestIDKeys: Set<String> = ["hb.request.id", "request-id"]
    private static let reservedKeys: Set<String> = ["time", "level", "service", "message", "requestId"]

    var logLevel: Logger.Level
    var metadata: Logger.Metadata = [:]
    var metadataProvider: Logger.MetadataProvider?
    private let service: String
    private let write: @Sendable (String) -> Void

    init(service: String, logLevel: Logger.Level, write: @escaping @Sendable (String) -> Void = JSONLogHandler.writeToStandardOutput) {
        self.service = service
        self.logLevel = logLevel
        self.write = write
    }

    subscript(metadataKey key: String) -> Logger.Metadata.Value? {
        get { metadata[key] }
        set { metadata[key] = newValue }
    }

    func log(event: LogEvent) {
        var merged = metadata
        merged.merge(metadataProvider?.get() ?? [:]) { $1 }
        merged.merge(event.metadata ?? [:]) { $1 }
        write(Self.line(time: Date(), level: event.level, service: service, message: "\(event.message)", metadata: merged))
    }

    /// One JSON object, without the trailing newline. Every string goes through `JSONEncoder`, so it is escaped correctly.
    static func line(time: Date, level: Logger.Level, service: String, message: String, metadata: Logger.Metadata) -> String {
        var fields: [(String, String)] = [
            ("time", time.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))),
            ("level", level.rawValue),
            ("service", service),
            ("message", message),
        ]
        let requestID = frameworkRequestIDKeys.lazy.compactMap { metadata[$0]?.description }.first ?? RequestLogContext.requestID
        if let requestID {
            fields.append(("requestId", requestID))
        }
        for (key, value) in metadata.sorted(by: { $0.key < $1.key })
        where !reservedKeys.contains(key) && !frameworkRequestIDKeys.contains(key) {
            fields.append((key, value.description))
        }
        return "{" + fields.map { "\(quoted($0.0)):\(quoted($0.1))" }.joined(separator: ",") + "}"
    }

    private static func quoted(_ text: String) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        return (try? String(decoding: encoder.encode(text), as: UTF8.self)) ?? "\"\""
    }

    /// One `write(2)` per line, so lines of concurrent requests never interleave and nothing waits in a buffer.
    @Sendable static func writeToStandardOutput(_ line: String) {
        FileHandle.standardOutput.write(Data((line + "\n").utf8))
    }
}

extension Logger.Level {
    /// `LOG_LEVEL`: `trace`, `debug`, `info`, `notice`, `warning`, `error` or `critical`; `info` when unset or empty.
    /// A typo stops start-up with a message instead of silently logging at the wrong level.
    static func fromEnvironment(_ environment: [String: String]) throws -> Logger.Level {
        guard let raw = environment["LOG_LEVEL"], !raw.isEmpty else { return .info }
        guard let level = Logger.Level(rawValue: raw.lowercased()) else {
            let allowed = Logger.Level.allCases.map(\.rawValue).joined(separator: ", ")
            throw AppConfiguration.InvalidConfiguration(description: "LOG_LEVEL must be one of \(allowed), got \(raw)")
        }
        return level
    }
}

/// Installs `JSONLogHandler` for every logger created afterwards. Call once, first thing in `main`.
func bootstrapLogging(service: String, environment: [String: String] = ProcessInfo.processInfo.environment) throws {
    let level = try Logger.Level.fromEnvironment(environment)
    LoggingSystem.bootstrap { _ in JSONLogHandler(service: service, logLevel: level) }
}
