import AppKit
import CoreGraphics

/// Keyboard event tap. It exists for two reasons only: to know *when* to look
/// at the focused field again, and to claim Tab/Esc while a suggestion is
/// showing. The typed character is compared with the suggestion on screen, so
/// the grey text can move with it, and then dropped. What is learned comes
/// from Accessibility only.
final class EventTap {
    static let marker: Int64 = 0x4754_5950   // tags the events we post ourselves

    /// Return true to swallow the key. `synthetic` marks keys posted by another program.
    var onKey: ((_ keyCode: Int64, _ flags: CGEventFlags, _ synthetic: Bool, _ typed: () -> String) -> Bool)?
    var onFlags: ((CGEventFlags) -> Void)?
    var onMouse: (() -> Void)?
    private var port: CFMachPort?

    func start() -> Bool {
        if port != nil { return true }
        let mask = CGEventMask(1 << CGEventType.keyDown.rawValue) | CGEventMask(1 << CGEventType.leftMouseUp.rawValue)
            | CGEventMask(1 << CGEventType.flagsChanged.rawValue)
        guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
                                           options: .defaultTap, eventsOfInterest: mask,
                                           callback: eventTapCallback,
                                           userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return false }
        self.port = port
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
        return true
    }

    fileprivate func reenable() {
        if let port { CGEvent.tapEnable(tap: port, enable: true) }
    }

    /// Type `text` into the focused app as synthetic Unicode key events.
    static func type(_ text: String) {
        let source = CGEventSource(stateID: .combinedSessionState)
        let units = Array(text.utf16)
        var i = 0
        while i < units.count {
            var j = min(i + 20, units.count)
            if j < units.count, UTF16.isLeadSurrogate(units[j - 1]) { j -= 1 }   // keep surrogate pairs together
            let chunk = Array(units[i..<j])
            for down in [true, false] {
                guard let e = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down) else { continue }
                e.flags = []
                e.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: chunk)
                e.setIntegerValueField(.eventSourceUserData, value: marker)
                e.post(tap: .cgSessionEventTap)
            }
            i = j
        }
    }
}

private func characters(_ event: CGEvent) -> String {
    var n = 0, units = [UniChar](repeating: 0, count: 8)
    event.keyboardGetUnicodeString(maxStringLength: units.count, actualStringLength: &n, unicodeString: &units)
    return String(decoding: units.prefix(n), as: UTF16.self)
}

private func eventTapCallback(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent,
                              refcon: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    guard let refcon else { return Unmanaged.passUnretained(event) }
    let tap = Unmanaged<EventTap>.fromOpaque(refcon).takeUnretainedValue()
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        tap.reenable()
        return Unmanaged.passUnretained(event)
    }
    if event.getIntegerValueField(.eventSourceUserData) == EventTap.marker {
        return Unmanaged.passUnretained(event)
    }
    if type == .keyDown {
        if tap.onKey?(event.getIntegerValueField(.keyboardEventKeycode), event.flags,
                      event.getIntegerValueField(.eventSourceUnixProcessID) != 0, { characters(event) }) == true { return nil }
    } else if type == .flagsChanged {
        tap.onFlags?(event.flags)
    } else {
        tap.onMouse?()
    }
    return Unmanaged.passUnretained(event)
}
