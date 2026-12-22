/// Finds the input source changes that a captured Caps Lock press caused on this Mac.
///
/// With "Use the Caps Lock key to switch to and from ABC" macOS switches the input source
/// from the keyboard itself, although the event tap consumed the key. That press was meant
/// for the host, so the change has to be undone here. The notice of the change can come
/// before or after the key event. Changes made in any other way are left alone.
/// Pure Swift, like KeyRouter; sources are identified by their id.
struct InputSourceKeeper {
    /// The switch can wait for the key to be released, so allow for a slow press.
    static let window = 1.0

    private var settled: String?
    private var lastPress = -Double.infinity
    private var lastChange: (from: String, time: Double)?

    /// Capture started with this source selected.
    mutating func begin(current: String?) {
        settled = current
        lastPress = -Double.infinity
        lastChange = nil
    }

    /// A Caps Lock press was taken for the host. Returns the source to select again, if any.
    mutating func capsLockPressed(at time: Double) -> String? {
        lastPress = time
        guard let change = lastChange, time - change.time < Self.window else { return nil }
        lastChange = nil
        settled = change.from
        return change.from
    }

    /// The selected source is now `current`. Returns the source to select again, if any.
    mutating func sourceChanged(to current: String, at time: Double, armed: Bool) -> String? {
        guard let settled, current != settled else { return nil }
        if time - lastPress < Self.window { return settled }
        guard armed else { return nil }
        lastChange = (settled, time)
        self.settled = current
        return nil
    }
}
