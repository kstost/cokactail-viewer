import Foundation

/// Keep the latest two 5 MiB segments across launches. File I/O stays off the
/// HID tap and UI thread. Only the serial queue touches the writer and formatter.
/// Lines go to the file only (mode 0600), not to the system log other processes can read.
enum Log {
    static let url: URL = {
        var folder = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".cokacremoteclient")
        // Separate installations must not rotate or overwrite each other's files.
        if let id = Bundle.main.bundleIdentifier, id != "com.cokacdir.cokacremote.viewer" {
            folder.appendPathComponent(id)
        }
        return folder.appendingPathComponent("log.txt")
    }()
    private static let queue = DispatchQueue(label: "com.cokacdir.cokacremote.viewer.log", qos: .utility)
    private static var file: FileHandle?
    private static var size: UInt64 = 0
    private static let limit: UInt64 = 5 * 1024 * 1024
    private static let formatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private static func openFile() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        if !fm.fileExists(atPath: url.path) {
            guard fm.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
            else { throw CocoaError(.fileWriteUnknown) }
        }
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        let handle = try FileHandle(forWritingTo: url)
        size = try handle.seekToEnd()
        file = handle
    }

    static func start() {
        write("---- CokacRemote Viewer launch ----")
    }

    static func write(_ message: String) {
        let time = Date()
        queue.async {
            let text = message.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\r", with: " ")
            let data = Data((formatter.string(from: time) + " " + text + "\n").utf8)
            do {
                if file == nil { try openFile() }
                if size + UInt64(data.count) > limit {
                    let previous = url.deletingLastPathComponent().appendingPathComponent("log.previous.txt")
                    try file?.close()
                    file = nil
                    let fm = FileManager.default
                    if fm.fileExists(atPath: previous.path) { try fm.removeItem(at: previous) }
                    try fm.moveItem(at: url, to: previous)
                    try openFile()
                }
                try file?.write(contentsOf: data)
                size += UInt64(data.count)
            } catch {
                file = nil
                NSLog("CokacRemoteViewer log error: %@", error.localizedDescription)
            }
        }
    }

    static func flush() {
        queue.sync { try? file?.synchronize() }
    }
}
