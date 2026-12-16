import Foundation

/// Value snapshot and generation shared by cancel/commit paths; delayed work uses the token.
struct ReversibleSession<Value> {
    private(set) var generation = 0
    private(set) var snapshot: Value?
    var isActive: Bool { snapshot != nil }
    mutating func begin(_ value: Value) {
        generation &+= 1
        snapshot = value
    }
    mutating func finish() -> Value? {
        generation &+= 1
        defer { snapshot = nil }
        return snapshot
    }
}
