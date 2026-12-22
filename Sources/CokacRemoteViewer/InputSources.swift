import Carbon
import Foundation

/// The keyboard input source selected on this Mac (main thread only).
enum InputSources {
    static let changed = Notification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String)

    static var currentID: String? {
        guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue() else { return nil }
        return id(of: source)
    }

    static func select(_ wanted: String) -> Bool {
        let filter = [kTISPropertyInputSourceID as String: wanted] as CFDictionary
        guard let list = TISCreateInputSourceList(filter, false)?.takeRetainedValue(),
              let source = (list as! [TISInputSource]).first else { return false }
        return TISSelectInputSource(source) == noErr
    }

    private static func id(of source: TISInputSource) -> String? {
        guard let value = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) else { return nil }
        return Unmanaged<CFString>.fromOpaque(value).takeUnretainedValue() as String
    }
}
