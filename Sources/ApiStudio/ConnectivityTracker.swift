import Foundation
import Network

/// Notes in the trail when the internet was missing. The system says when there is no network at
/// all; a connection is tried only when an API call got no response and, while offline in the
/// foreground, until the internet is back. Everything runs on `queue`.
final class ConnectivityTracker {
    typealias Reach = (_ targets: [(String, UInt16)], _ done: @escaping (Bool) -> Void) -> Void

    private let trail: ActivityTrail
    private let queue: DispatchQueue
    private let reach: Reach
    private var monitor: NWPathMonitor?
    private(set) var connection: String?
    private(set) var online: Bool?
    private var lastOnlineAt = Date.distantPast
    private var offlineSince = Date()
    private var lastWorkingNote = Date.distantPast
    private var apiHost: (String, UInt16)?
    private var foreground = true
    private var checking = false
    private var offlineChecks = 0
    private var generation = 0

    init(trail: ActivityTrail, queue: DispatchQueue, reach: Reach? = nil) {
        self.trail = trail
        self.queue = queue
        self.reach = reach ?? { targets, done in ConnectivityTracker.canReachAny(targets, queue: queue, done: done) }
    }

    func start() {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            self?.pathChanged(to: ConnectivityTracker.describe(path))
        }
        monitor.start(queue: queue)
        self.monitor = monitor
    }

    func stop() {
        monitor?.cancel()
        monitor = nil
        generation += 1
        foreground = false
    }

    func pathChanged(to connection: String) {
        self.connection = connection
        if connection == "none" { setOffline(at: Date()) } else if online == false { check() }
    }

    func setForeground(_ foreground: Bool) {
        self.foreground = foreground
        offlineChecks = 0
        if foreground, online == false { check() }
    }

    func onApiCall(url: String, statusCode: Int, cancelled: Bool, startedAt: Date) {
        let parsed = URL(string: url)
        if let host = parsed?.host { apiHost = (host, UInt16(exactly: parsed?.port ?? (parsed?.scheme == "http" ? 80 : 443)) ?? 443) }
        if cancelled { return }
        if statusCode != 0 {
            if online == false { return check() } // may come from the app's own cache
            online = true
            lastOnlineAt = Date()
        } else if online != false {
            check(failedHost: parsed?.host ?? "the server", failedAt: startedAt)
        }
    }

    private func check(failedHost: String? = nil, failedAt: Date? = nil) {
        guard !checking else { return }
        if connection == "none" { return setOffline(at: failedAt ?? Date()) }
        checking = true
        let current = generation
        reach([apiHost, ("cloudflare.com", 443), ("8.8.8.8", 53)].compactMap { $0 }) { [weak self] works in
            guard let self = self, current == self.generation else { return }
            self.checking = false
            if works { self.setOnline(failedHost: failedHost) } else { self.setOffline(at: failedAt ?? Date()) }
        }
    }

    private func setOffline(at noticed: Date) {
        if online != false {
            online = false
            offlineChecks = 0
            offlineSince = max(noticed, lastOnlineAt) // not before the last call that got through
            let isConnected = connection != nil && connection != "none"
            trail.record("network", isConnected ? "No internet, although connected to \(connection!)" : "No internet: the device had no network",
                         level: "warning", data: ["online": false, "connection": connection.map(JSONValue.string) ?? .null],
                         timestamp: ISO8601.string(from: offlineSince))
        }
        // Without a network the system tells us when one is back.
        guard foreground, connection != "none" else { return }
        let delays: [TimeInterval] = [10, 20, 30, 60]
        let delay = delays[min(offlineChecks, delays.count - 1)]
        offlineChecks += 1
        generation += 1
        let current = generation
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self = self, current == self.generation, self.foreground, self.online == false else { return }
            self.check()
        }
    }

    private func setOnline(failedHost: String?) {
        let wasOffline = online == false
        let now = Date()
        online = true
        lastOnlineAt = now
        let via = connection.map { $0 == "other" ? "" : " (\($0))" } ?? ""
        let connectionValue = connection.map(JSONValue.string) ?? .null
        if wasOffline {
            let away = now.timeIntervalSince(offlineSince)
            trail.record("network", "Internet back\(via) after about \(formatDuration(away))",
                         data: ["online": true, "offline_ms": .int(Int64(away * 1000)), "connection": connectionValue])
        } else if let host = failedHost, now.timeIntervalSince(lastWorkingNote) >= 60 {
            lastWorkingNote = now
            trail.record("network", "Internet was working\(via) when the call to \(host) got no response",
                         data: ["online": true, "connection": connectionValue])
        }
    }

    private static func describe(_ path: NWPath) -> String {
        guard path.status == .satisfied else { return "none" }
        if path.usesInterfaceType(.wifi) { return "Wi-Fi" }
        if path.usesInterfaceType(.cellular) { return "mobile data" }
        if path.usesInterfaceType(.wiredEthernet) { return "ethernet" }
        return "other"
    }

    /// Whether any target accepts a connection within 5 s. Nothing is sent. `done` runs once, on `queue`.
    static func canReachAny(_ targets: [(String, UInt16)], queue: DispatchQueue, done: @escaping (Bool) -> Void) {
        var connections: [NWConnection] = []
        var left = targets.count
        var finished = false
        func finish(_ result: Bool) {
            guard !finished else { return }
            finished = true
            connections.forEach { $0.cancel() }
            connections = []
            done(result)
        }
        for (host, port) in targets {
            let connection = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port) ?? .https, using: .tcp)
            var answered = false
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: finish(true)
                case .waiting, .failed: // refused, or no route
                    if answered { return }
                    answered = true
                    left -= 1
                    if left == 0 { finish(false) }
                default: break
                }
            }
            connections.append(connection)
        }
        connections.forEach { $0.start(queue: queue) }
        queue.asyncAfter(deadline: .now() + 5) { finish(false) }
    }
}
