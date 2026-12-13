import CoreAudio
import Foundation

/// One real audio input device on this Mac - never the fabricated
/// "Automatic" entry, which the right-click menu (`AppDelegate.deviceMenu()`)
/// adds on top of whatever this file enumerates.
///
/// `uid` is what gets persisted and matched back against next launch's
/// device list (`AudioRecorder.preferredInputDeviceUID`); `id` is only good
/// for the current session - Core Audio hands out a fresh `AudioDeviceID` on
/// every reconnect and every reboot - so a stored pin must always be a
/// `uid`, never an `id`.
struct AudioInputDevice: Equatable {
    let id: AudioDeviceID
    let uid: String
    let name: String
    /// Core Audio's transport type is built-in: the Mac's own microphone.
    /// The owner's rule (5 September): this is the input unless a person
    /// picks another one by hand. Never inferred, never "automatic".
    var isBuiltIn: Bool = false
}

/// Reads the real input-capable devices on this Mac through Core Audio.
///
/// This hits actual hardware (`kAudioHardwarePropertyDevices`) and is
/// deliberately not exercised by any test in this project for that reason -
/// see `AudioInputDeviceResolverTests` for what is proven about device
/// pinning instead, and this task's own report for what that leaves
/// unverified: nobody has run this against a real second input device as
/// part of the automated suite.
enum AudioInputDeviceLister {

    /// The device macOS currently calls the default input, by id. One
    /// property read on the system object - it does not walk the device
    /// list, which is the call that stalls (see `AudioRecorder`).
    static func defaultInputDeviceID() -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID
        )
        return status == noErr && deviceID != 0 ? deviceID : nil
    }

    static func listInputDevices() -> [AudioInputDevice] {
        guard let deviceIDs = allDeviceIDs() else { return [] }
        return deviceIDs.compactMap(inputDevice(for:))
    }

    private static func allDeviceIDs() -> [AudioDeviceID]? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        var status = AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size)
        guard status == noErr else { return nil }
        guard size > 0 else { return [] }

        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var ids = [AudioDeviceID](repeating: 0, count: count)
        status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids)
        guard status == noErr else { return nil }
        return ids
    }

    /// `nil` when the device has no input streams at all (an output-only
    /// device, e.g. most displays and speakers) or when either read fails -
    /// both are "leave it out of the list", not an error worth surfacing.
    private static func inputDevice(for id: AudioDeviceID) -> AudioInputDevice? {
        guard hasInputStreams(id),
              let uid = stringProperty(id, selector: kAudioDevicePropertyDeviceUID),
              let name = stringProperty(id, selector: kAudioObjectPropertyName)
        else { return nil }
        return AudioInputDevice(id: id, uid: uid, name: name, isBuiltIn: transportIsBuiltIn(id))
    }

    /// The Mac's own microphone, if Core Audio reports one.
    static func builtInMicrophone() -> AudioInputDevice? {
        listInputDevices().first { $0.isBuiltIn }
    }

    private static func transportIsBuiltIn(_ id: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &transport) == noErr else { return false }
        return transport == kAudioDeviceTransportTypeBuiltIn
    }

    /// Whether this device can actually record - it has at least one input
    /// channel, not merely an input scope.
    ///
    /// The size alone does not answer this, which is what the previous
    /// version of this function got wrong and why "MacBook Pro Speakers" and
    /// "MMAudio Device (UI Sounds)" were offered as microphones. An
    /// `AudioBufferList` carrying no buffers is still a struct with a
    /// `mNumberBuffers` field in it, so Core Audio reports four bytes rather
    /// than zero for an output-only device and `size > 0` was true for every
    /// device on the Mac. The buffer list has to be read and its channels
    /// counted.
    private static func hasInputStreams(_ id: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr, size > 0 else {
            return false
        }
        let raw = UnsafeMutableRawPointer.allocate(
            byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, raw) == noErr else { return false }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.contains { $0.mNumberChannels > 0 }
    }

    private static func stringProperty(_ id: AudioDeviceID, selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value)
        guard status == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }
}

/// Resolves a pinned device UID against the devices Core Audio reports right
/// now. Pure - no Core Audio call, no I/O - so this is the part of device
/// pinning an automated test can actually cover.
enum AudioInputDeviceResolver {

    /// `nil` means Automatic: either nothing has ever been pinned, or the
    /// device that was pinned is not in `available` right now (unplugged,
    /// asleep, or simply never existed on this Mac). Both must resolve the
    /// same way - a pinned device going away must fall back to the system
    /// default rather than fail to record, never surface as a silent
    /// recording failure. See `AudioRecorder.startRecording()`, which is
    /// what actually acts on this.
    static func resolve(pinnedUID: String?, available: [AudioInputDevice]) -> AudioInputDevice? {
        guard let pinnedUID, !pinnedUID.isEmpty else { return nil }
        return available.first { $0.uid == pinnedUID }
    }
}

/// Turns a device list into the rows the right-click menu shows - "Automatic"
/// first, then whatever Core Audio reported - with no Core Audio call
/// anywhere in it. This is the part `AudioInputDevicesTests` can prove never
/// crashes and behaves sanely when the device list is empty, which is a real
/// case (a sandboxed CI machine, a Mac with every input muted at the OS
/// level) and must never be treated as a hardware fault.
enum AudioInputDeviceMenuBuilder {

    struct Row: Equatable {
        /// The Automatic row carries `AudioRecorder.systemDefaultUID`; a
        /// device row carries that device's uid.
        let uid: String?
        let name: String
        let isSelected: Bool
    }

    /// `pinnedUID` is the stored preference: nil means the Mac's own
    /// microphone (the default since 5 September), the sentinel means "follow
    /// the system", anything else names a device.
    static func rows(pinnedUID: String?, available: [AudioInputDevice]) -> [Row] {
        let builtIn = available.first { $0.isBuiltIn }
        let followsSystem = pinnedUID == AudioRecorder.systemDefaultUID
        let effectiveUID = followsSystem ? nil : (pinnedUID ?? builtIn?.uid)
        let resolved = AudioInputDeviceResolver.resolve(pinnedUID: effectiveUID, available: available)
        var rows = [Row(uid: AudioRecorder.systemDefaultUID, name: "Automatic", isSelected: resolved == nil)]
        for device in available {
            rows.append(Row(uid: device.uid, name: device.name, isSelected: resolved?.uid == device.uid))
        }
        return rows
    }
}
