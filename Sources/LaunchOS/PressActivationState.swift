/// A hold enters editing; its release must never become an activation click.
struct PressActivationState {
    private var allowsClick = false
    mutating func begin() { allowsClick = true }
    mutating func longPressFired() { allowsClick = false }
    mutating func cancel() { allowsClick = false }
    mutating func consumeClick() -> Bool {
        defer { allowsClick = false }
        return allowsClick
    }
}
