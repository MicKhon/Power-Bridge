import Foundation

struct BluetoothRecovery {
    private var retryDelay: TimeInterval = 0.5

    mutating func nextDelay(limit: TimeInterval = 8) -> TimeInterval {
        defer { retryDelay = min(retryDelay * 2, limit) }
        return min(retryDelay, limit)
    }

    mutating func connected() {
        retryDelay = 0.5
    }
}

struct BluetoothHeartbeat {
    enum Action { case idle, ping, reconnect }

    private var lastReceived: TimeInterval
    private var lastPing: TimeInterval

    init(now: TimeInterval) {
        lastReceived = now
        lastPing = now
    }

    mutating func received(at now: TimeInterval) {
        lastReceived = now
    }

    mutating func check(at now: TimeInterval, authenticated: Bool) -> Action {
        if now - lastReceived >= (authenticated ? 12 : 8) { return .reconnect }
        if authenticated && now - lastPing >= 3 {
            lastPing = now
            return .ping
        }
        return .idle
    }
}
