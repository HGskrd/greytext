import CoreAudio
import Foundation

/// Decides whether text appearing without keystrokes is dictation.
///
/// Dictation tools insert text while, or shortly after, they hold the
/// microphone. Greytext only asks macOS *which process* is using the mic; it
/// never opens the microphone, and no sound is recorded.
struct DictationGate {
    /// Holding the mic in these means a conversation, not dictation.
    static let callApps = ["us.zoom", "com.microsoft.teams", "com.apple.facetime", "com.apple.avconferenced", "com.apple.telephonyutilities",
                           "com.cisco.webex", "com.webex", "com.hnc.discord", "com.skype", "com.apple.voicememos",
                           "com.apple.photobooth", "com.apple.quicktimeplayer", "com.obsproject", "com.apple.replayd"]
    /// Transcription can take a while after the mic closes.
    static let grace = 20.0
    /// Nobody dictates one passage for this long; it is a call in a browser.
    static let longest = 600.0

    private(set) var since: Double?
    private var until = 0.0
    var isListening: Bool { since != nil }

    /// `owners` are the bundle ids recording right now.
    mutating func update(owners: [String], now: Double) {
        let speaking = owners.contains { id in !Self.callApps.contains { id.lowercased().hasPrefix($0) } }
            && !owners.contains { id in Self.callApps.contains { id.lowercased().hasPrefix($0) } }
        if speaking {
            if since == nil { since = now }
            until = now - since! < Self.longest ? now + Self.grace : 0
        } else {
            since = nil
        }
    }

    func isOpen(now: Double) -> Bool { now < until }
}

/// Reads microphone ownership from CoreAudio. Needs no microphone permission.
enum MicUsers {
    private static func value<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ initial: T) -> T? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var v = initial, size = UInt32(MemoryLayout<T>.size)
        let status = withUnsafeMutablePointer(to: &v) { AudioObjectGetPropertyData(object, &address, 0, nil, &size, $0) }
        return status == noErr ? v : nil
    }

    fileprivate static func list(_ selector: AudioObjectPropertySelector) -> [AudioObjectID] {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &ids) == noErr else { return [] }
        return ids
    }

    static func current() -> [String] {
        // Usually nothing is running, and this one check per device settles it.
        guard list(kAudioHardwarePropertyDevices).contains(where: {
            value($0, kAudioDevicePropertyDeviceIsRunningSomewhere, UInt32(0)) == 1
        }) else { return [] }
        guard #available(macOS 14.4, *) else { return [] }
        return list(kAudioHardwarePropertyProcessObjectList).compactMap { process in
            guard value(process, kAudioProcessPropertyIsRunningInput, UInt32(0)) == 1 else { return nil }
            return (value(process, kAudioProcessPropertyBundleID, "" as CFString) ?? "" as CFString) as String
        }
    }
}

/// Watch process input activity, not device output. Music playing through the
/// same device shouldn't make an idle app enumerate every audio process.
final class MicrophoneMonitor {
    private var processes = Set<AudioObjectID>()
    private var active = false
    private var changed: (() -> Void)?
    private(set) var needsPolling = false
    private lazy var listChanged: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
        if #available(macOS 14.4, *), let self, self.active { self.reconcile() }
    }
    private lazy var activityChanged: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
        self?.changed?()
    }

    private func listen(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                        _ block: @escaping AudioObjectPropertyListenerBlock, add: Bool) -> Bool {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        if add { return AudioObjectAddPropertyListenerBlock(object, &address, .main, block) == noErr }
        return AudioObjectRemovePropertyListenerBlock(object, &address, .main, block) == noErr
    }

    func start(_ changed: @escaping () -> Void) {
        guard #available(macOS 14.4, *), !active else { return }
        self.changed = changed
        active = listen(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList, listChanged, add: true)
        if active { reconcile() }
        else { needsPolling = true; changed() }
    }

    @available(macOS 14.4, *)
    private func reconcile() {
        let ids = Set(MicUsers.list(kAudioHardwarePropertyProcessObjectList))
        for id in processes.subtracting(ids) {
            _ = listen(id, kAudioProcessPropertyIsRunningInput, activityChanged, add: false)
            processes.remove(id)
        }
        for id in ids.subtracting(processes) {
            if listen(id, kAudioProcessPropertyIsRunningInput, activityChanged, add: true) { processes.insert(id) }
        }
        needsPolling = processes != ids
        changed?()
    }

    func stop() {
        changed = nil
        guard #available(macOS 14.4, *), active else { return }
        active = false
        _ = listen(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList, listChanged, add: false)
        for id in processes { _ = listen(id, kAudioProcessPropertyIsRunningInput, activityChanged, add: false) }
        processes.removeAll()
    }
    deinit { stop() }
}
