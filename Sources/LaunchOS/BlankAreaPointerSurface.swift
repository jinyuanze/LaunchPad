import AppKit
import SwiftUI
import os

/// Blank-space input has a native mouse lifetime, independent of SwiftUI's
/// gesture-state reset transactions and the pager's settling animation.
struct BlankAreaPointerSurface: NSViewRepresentable {
    enum Phase { case began, changed, ended, cancelled }
    struct Event {
        let id: UUID
        let phase: Phase
        let start: CGPoint
        let location: CGPoint
    }
    var reboundDeadline: () -> TimeInterval? = { nil }
    var dismissOnReboundTap: () -> Void = {}
    var onEvent: (Event) -> Void

    func makeNSView(context: Context) -> PointerView {
        let view = PointerView()
        view.allowedTouchTypes = [.indirect]
        view.wantsRestingTouches = true
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ view: PointerView, context: Context) {
        view.onEvent = onEvent
        view.reboundDeadline = reboundDeadline
        view.dismissOnReboundTap = dismissOnReboundTap
    }

    static func dismantleNSView(_ view: PointerView, coordinator: ()) {
        view.cancel()
    }

    final class PointerView: NSView {
        var onEvent: ((Event) -> Void)?
        private var pointerID: UUID?
        private var start: CGPoint = .zero

        var reboundDeadline: () -> TimeInterval? = { nil }
        var dismissOnReboundTap: () -> Void = {}
        private var contact: NSTouch?
        private var beganAt: TimeInterval = 0
        private var beganDuringRebound: TimeInterval = 0
        private var pendingDismissal: DispatchWorkItem?
        private static let log = Logger(subsystem: "app.launchos.replica", category: "ReboundTap")

        override func touchesBegan(with event: NSEvent) {
            cancelTouch()
            let touching = event.touches(matching: .touching, in: self)
            guard pointerID == nil, let deadline = reboundDeadline(), event.timestamp <= deadline,
                  event.timestamp >= deadline - 0.5, touching.count == 1,
                  let touch = touching.first, touch.phase == .began, !touch.isResting else { return }
            let preferences = ["com.apple.AppleMultitouchTrackpad", "com.apple.driver.AppleBluetoothMultitouch.trackpad"]
                .compactMap { CFPreferencesCopyAppValue("Clicking" as CFString, $0 as CFString) as? Bool }
            guard !preferences.isEmpty, preferences.allSatisfy({ $0 }) else { return }
            beganDuringRebound = deadline
            contact = touch
            beganAt = event.timestamp
            Self.log.debug("Single contact began during page settling")
        }

        private func matchesContact(_ touch: NSTouch) -> Bool {
            guard let contact, touch.identity.isEqual(contact.identity) else { return false }
            let dx = (touch.normalizedPosition.x - contact.normalizedPosition.x) * touch.deviceSize.width
            let dy = (touch.normalizedPosition.y - contact.normalizedPosition.y) * touch.deviceSize.height
            return !touch.isResting && hypot(dx, dy) < 6
        }

        override func touchesMoved(with event: NSEvent) {
            let touches = event.touches(matching: .touching, in: self)
            if touches.count != 1 || !touches.allSatisfy(matchesContact) { cancelTouch() }
        }

        override func touchesEnded(with event: NSEvent) {
            let ended = event.touches(matching: .ended, in: self)
            guard event.touches(matching: .touching, in: self).isEmpty, ended.count == 1,
                  let touch = ended.first, matchesContact(touch),
                  event.timestamp - beganAt <= 0.24 else { cancelTouch(); return }
            contact = nil
            // Give a synthesized mouseDown first refusal. The completion only
            // dismisses the same visible panel if it still accepts a blank tap.
            let deadline = beganDuringRebound
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.window?.isKeyWindow == true, self.reboundDeadline() == deadline else { return }
                Self.log.info("Dismissed via single contact during page settling")
                self.dismissOnReboundTap()
            }
            pendingDismissal = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.035, execute: work)
        }

        override func touchesCancelled(with event: NSEvent) { cancelTouch() }

        private func cancelTouch() {
            contact = nil
            pendingDismissal?.cancel()
            pendingDismissal = nil
        }

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) {
            if let deadline = reboundDeadline(), event.timestamp <= deadline {
                Self.log.debug("Mouse down during page settling")
            }
            cancel()
            let id = UUID()
            pointerID = id
            start = event.locationInWindow
            onEvent?(Event(id: id, phase: .began, start: start, location: start))
        }

        override func mouseDragged(with event: NSEvent) {
            guard let id = pointerID else { return }
            onEvent?(Event(id: id, phase: .changed, start: start, location: event.locationInWindow))
        }

        override func mouseUp(with event: NSEvent) {
            guard let id = pointerID else { return }
            pointerID = nil
            onEvent?(Event(id: id, phase: .ended, start: start, location: event.locationInWindow))
        }

        func cancel() {
            cancelTouch()
            guard let id = pointerID else { return }
            pointerID = nil
            onEvent?(Event(id: id, phase: .cancelled, start: start, location: start))
        }
    }
}
