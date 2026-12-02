import Foundation

public struct RolloutStatus: Decodable { public let busy: Bool }

public struct RolloutIdle {
    private var since: Date?
    public init() {}
    public mutating func ready(active: Bool, busy: Bool, now: Date = Date()) -> Bool {
        if active || busy { since = nil; return false }
        if since == nil { since = now }
        return now.timeIntervalSince(since!) >= 60
    }
}
