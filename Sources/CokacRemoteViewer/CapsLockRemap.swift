import Foundation

/// Makes the keyboard driver report Caps Lock as another key while the keyboard is captured.
///
/// With "Use the Caps Lock key to switch to and from ABC" macOS switches this Mac's input
/// source from the keyboard itself, before any event tap. Under another key code there is no
/// Caps Lock press for it to act on. The change is made with `hidutil`, which needs no
/// special permission; mappings the user already has are kept.
///
/// A helper process holds the way back: it waits on a pipe from this app and restores the
/// earlier mapping when the pipe closes, which also happens if the app crashes or is killed.
final class CapsLockRemap: @unchecked Sendable {
    struct Pair: Equatable {
        let source: UInt64
        let destination: UInt64
    }

    /// Caps Lock to F20: a key Apple keyboards do not have, with a macOS key code (90).
    static let standIn = Pair(source: 0x7_0000_0039, destination: 0x7_0000_006F)

    private let tool: String
    private let log: (String) -> Void
    private let queue = DispatchQueue(label: "com.cokacdir.cokacremote.viewer.capslock", qos: .userInitiated)
    // Touched only on the queue.
    private var helper: (process: Process, hold: FileHandle)?

    init(tool: String = "/usr/bin/hidutil", log: @escaping (String) -> Void) {
        self.tool = tool
        self.log = log
    }

    /// `completion` gets whether Caps Lock is now reported as the stand-in key.
    func enable(completion: @escaping (Bool) -> Void) {
        queue.async { completion(self.start()) }
    }

    func disable() {
        queue.async { self.stop() }
    }

    /// Returns once everything asked for so far has been done. Call on quit.
    func finish() {
        queue.sync {}
    }

    /// Removes a mapping left behind by an earlier run (its helper was killed as well).
    func removeLeftover() {
        queue.async {
            guard self.helper == nil, let current = self.read(), current.contains(Self.standIn) else { return }
            _ = self.run(["property", "--set", Self.json(current.filter { $0 != Self.standIn })])
            self.log("Caps Lock mapping of an earlier run removed")
        }
    }

    private func start() -> Bool {
        if helper != nil { return true }
        guard let current = read() else {
            log("Caps Lock not remapped: the current key mapping could not be read")
            return false
        }
        let original = current.filter { $0 != Self.standIn }
        guard !original.contains(where: { $0.source == Self.standIn.source }) else {
            log("Caps Lock not remapped: it already has a mapping of its own")
            return false
        }
        guard startHelper(restoring: original) else {
            log("Caps Lock not remapped: the helper did not start")
            return false
        }
        _ = run(["property", "--set", Self.json(original + [Self.standIn])])
        guard read()?.contains(Self.standIn) == true else {
            log("Caps Lock not remapped: macOS did not take the mapping")
            stop()
            return false
        }
        log("Caps Lock remapped: this Mac does not act on it")
        return true
    }

    private func startHelper(restoring original: [Pair]) -> Bool {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "trap '' HUP INT TERM; cat >/dev/null; exec \"$1\" property --set \"$2\"",
                             "sh", tool, Self.json(original)]
        process.standardInput = pipe
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return false }
        helper = (process, pipe.fileHandleForWriting)
        return true
    }

    private func stop() {
        guard let (process, hold) = helper else { return }
        helper = nil
        try? hold.close()
        process.waitUntilExit()
        log("Caps Lock mapping \(process.terminationStatus == 0 ? "restored" : "could not be restored")")
    }

    private func read() -> [Pair]? {
        run(["property", "--get", "UserKeyMapping"]).flatMap(Self.parse)
    }

    private func run(_ arguments: [String]) -> String? {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return process.terminationStatus == 0 ? String(decoding: data, as: UTF8.self) : nil
    }

    // MARK: - hidutil's formats

    private static let sourceKey = "HIDKeyboardModifierMappingSrc"
    private static let destinationKey = "HIDKeyboardModifierMappingDst"

    static func json(_ pairs: [Pair]) -> String {
        let items = pairs.map { "{\"\(sourceKey)\":\($0.source),\"\(destinationKey)\":\($0.destination)}" }
        return "{\"UserKeyMapping\":[" + items.joined(separator: ",") + "]}"
    }

    /// Nil for anything not understood in full, so that a user's mapping is never lost.
    static func parse(_ output: String) -> [Pair]? {
        let text = output.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty || text == "(null)" { return [] }
        guard let data = text.data(using: .utf8),
              let list = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [Any] else { return nil }
        var pairs: [Pair] = []
        for item in list {
            guard let entry = item as? [String: Any],
                  let source = number(entry[sourceKey]), let destination = number(entry[destinationKey]) else { return nil }
            pairs.append(Pair(source: source, destination: destination))
        }
        return pairs
    }

    private static func number(_ value: Any?) -> UInt64? {
        if let number = value as? NSNumber { return number.uint64Value }
        guard let text = value as? String else { return nil }
        return text.lowercased().hasPrefix("0x") ? UInt64(text.dropFirst(2), radix: 16) : UInt64(text)
    }
}
