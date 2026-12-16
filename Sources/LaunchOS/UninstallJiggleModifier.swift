import SwiftUI

// Explicit type alias selects the property wrapper, not the newer SDK macro.
typealias InteractionState<Value> = SwiftUI.State<Value>

/// Independent symmetric rotation and bounce; recreated cells also start moving.
struct UninstallJiggleModifier: ViewModifier {
    let isEnabled: Bool
    let identity: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @InteractionState private var oscillating = false

    private var active: Bool { isEnabled && !reduceMotion }
    private var phase: Double {
        Double(identity.utf8.reduce(0) { ($0 &* 31 &+ Int($1)) & 255 }) / 255 * 0.03
    }

    private var fraction: Double { phase / 0.03 }
    private var angle: Double { 0.024 + fraction * 0.006 }
    private var bounce: Double { 0.8 + fraction * 0.6 }

    func body(content: Content) -> some View {
        content
            .rotationEffect(.radians(active ? (oscillating ? angle : -angle) : 0))
            .animation(active ? .easeInOut(duration: 0.105 + fraction * 0.02).repeatForever(autoreverses: true) : nil,
                       value: oscillating)
            .offset(y: active ? (oscillating ? bounce : -bounce) : 0)
            .animation(active ? .easeInOut(duration: 0.12 + fraction * 0.025).repeatForever(autoreverses: true) : nil,
                       value: oscillating)
            .task(id: active) {
                var reset = Transaction()
                reset.disablesAnimations = true
                withTransaction(reset) { oscillating = false }
                guard active else { return }
                // Stagger icons deterministically; this phase is a replica design choice.
                do { try await Task.sleep(for: .seconds(0.01 + phase)) }
                catch { return }
                guard !Task.isCancelled else { return }
                oscillating = true
            }
    }
}
