import Foundation
import Hummingbird
import Logging

/// The gateway in front of the Budget Service replicas: the analogue of a Kubernetes Service.
/// Settings: `HOST`, `PORT`, `UPSTREAMS_FILE` (one replica port per line), `SERVICE_VERSION`, `LOG_LEVEL`.
@main
struct App {
    static func main() async {
        do {
            try bootstrapLogging(service: serviceName)
            let environment = ProcessInfo.processInfo.environment
            guard let upstreamsFile = environment["UPSTREAMS_FILE"], !upstreamsFile.isEmpty else {
                throw InvalidConfiguration(description: "UPSTREAMS_FILE is required: a file with one upstream port per line")
            }
            let client = makeUpstreamClient()
            let gateway = Gateway(
                pool: UpstreamPool(), upstreamsFile: upstreamsFile, client: client, version: environment["SERVICE_VERSION"] ?? "dev")
            let app = buildApplication(
                gateway: gateway,
                hostname: environment["HOST"].flatMap { $0.isEmpty ? nil : $0 } ?? "127.0.0.1",
                port: environment["PORT"].flatMap(Int.init) ?? 8082
            )
            try await app.runService()
            try await client.shutdown()
        } catch {
            Logger(label: serviceName).critical("\(error)")
            exit(1)
        }
    }
}

struct InvalidConfiguration: Error, CustomStringConvertible {
    let description: String
}
