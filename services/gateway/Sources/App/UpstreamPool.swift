/// What the gateway knows about one replica; also a row of `GET /gateway/status`.
struct Upstream: Codable, Equatable, Sendable {
    let port: Int
    /// `GET /health` answered 200: the replica and its database work.
    var ready = false
    /// `GET /` answered 200: the process serves requests, even when the database is down.
    var alive = false
    /// Requests sent to it and not yet answered.
    var inFlight = 0
    /// Removed from the upstreams file: takes no new requests and disappears once `inFlight` is zero.
    var draining = false
}

/// The list of replicas and whose turn it is. An actor, because requests and health probes change it concurrently.
actor UpstreamPool {
    private(set) var upstreams: [Upstream] = []
    private var turn = 0

    /// Applies the upstreams file. A removed replica stays listed while it still has requests in flight.
    func setPorts(_ ports: [Int]) {
        for index in upstreams.indices {
            upstreams[index].draining = !ports.contains(upstreams[index].port)
        }
        upstreams.removeAll { $0.draining && $0.inFlight == 0 }
        for port in ports where !upstreams.contains(where: { $0.port == port }) {
            upstreams.append(Upstream(port: port))
        }
    }

    func setHealth(port: Int, ready: Bool, alive: Bool) {
        guard let index = upstreams.firstIndex(where: { $0.port == port }) else { return }
        upstreams[index].ready = ready
        upstreams[index].alive = alive
    }

    /// Round robin over the ready replicas; when none is ready, over the alive ones: with PostgreSQL down every
    /// replica is unready but still serves cached summaries. `nil` when there is nobody to ask.
    func acquire(excluding: Int? = nil) -> Int? {
        let usable = upstreams.filter { !$0.draining && $0.port != excluding }
        var candidates = usable.filter(\.ready)
        if candidates.isEmpty { candidates = usable.filter(\.alive) }
        guard !candidates.isEmpty else { return nil }
        turn += 1
        let port = candidates[turn % candidates.count].port
        if let index = upstreams.firstIndex(where: { $0.port == port }) {
            upstreams[index].inFlight += 1
        }
        return port
    }

    func release(_ port: Int) {
        guard let index = upstreams.firstIndex(where: { $0.port == port }) else { return }
        upstreams[index].inFlight -= 1
    }
}
