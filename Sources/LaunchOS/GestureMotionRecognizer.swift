import Foundation

/// Pure recognition state. All mutation is owned by the monitor's main queue.
struct GestureMotionRecognizer {
    enum Action { case show, hide }

    private(set) var state: TrackpadGestureState = .idle
    private var initialDistance: CGFloat = 0
    private var lastTriggerTime: TimeInterval = -.infinity
    private let cooldown: TimeInterval = 0.45
    private let pinchThreshold: CGFloat = 0.016

    mutating func reset() {
        state = .idle
        initialDistance = 0
    }

    mutating func process(fingerCount: Int, averageDistance: CGFloat,
                          preference: TrackpadGestureType, isVisible: Bool,
                          now: TimeInterval) -> Action? {
        let matches: Bool
        switch preference {
        case .off: matches = false
        case .three: matches = fingerCount == 3
        case .four: matches = fingerCount >= 4
        case .five: matches = fingerCount >= 5
        }
        guard matches, averageDistance.isFinite, averageDistance >= 0 else {
            reset()
            return nil
        }
        // A completed physical gesture cannot trigger again until fingers lift.
        guard state != .completed, now - lastTriggerTime > cooldown else { return nil }
        if state == .idle {
            state = .began
            initialDistance = averageDistance
            return nil
        }
        state = .tracking
        let delta = averageDistance - initialDistance
        let action: Action?
        if delta < -pinchThreshold && !isVisible {
            action = .show
        } else if delta > pinchThreshold && isVisible {
            action = .hide
        } else {
            action = nil
        }
        if action != nil {
            state = .completed
            lastTriggerTime = now
        }
        return action
    }
}

/// The hardware callback can only capture a token; UI state stays on the main queue.
final class GestureFrameSession {
    private let lock = NSLock()
    private var generation: UInt64 = 0
    private var active = false

    func begin() {
        lock.lock()
        defer { lock.unlock() }
        generation &+= 1
        active = true
    }

    func end() {
        lock.lock()
        defer { lock.unlock() }
        generation &+= 1
        active = false
    }

    func token() -> UInt64? {
        lock.lock()
        defer { lock.unlock() }
        return active ? generation : nil
    }

    func accepts(_ token: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return active && generation == token
    }
}
