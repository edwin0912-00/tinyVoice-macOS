import AVFoundation
import AudioToolbox
import CoreAudio

/// A Core Audio HAL input unit bound to ONE device before it initialises.
///
/// This exists because `AVAudioEngine.inputNode` cannot be told which device
/// to use until after it has been created, and creating it binds an AUHAL to
/// the system default input first. Measured 7 September with AirPods as the
/// default: that single touch dropped them from A2DP (48 kHz, stereo) to the
/// 24 kHz headset profile, and the owner's music went mono for as long as
/// the engine lived. Here the device is set on the unit before
/// `AudioUnitInitialize`, so the default device is never opened at all -
/// proven in isolation: 48 kHz before, during and after a pre-pinned unit
/// with input enabled.
///
/// The unit hands each rendered buffer to `onBuffer` on the realtime IO
/// thread; the caller converts and writes off that thread.
final class PinnedInputUnit {
    enum Failure: Error, CustomStringConvertible {
        case noComponent
        case status(String, OSStatus)
        case noFormat
        var description: String {
            switch self {
            case .noComponent: return "no HAL output component"
            case .status(let step, let code): return "\(step) failed (\(code))"
            case .noFormat: return "device reported no usable input format"
            }
        }
    }

    let deviceID: AudioDeviceID
    /// What `onBuffer` receives: the device's own rate, one channel, Float32.
    let clientFormat: AVAudioFormat
    private var unit: AudioUnit?
    private var onBuffer: ((AVAudioPCMBuffer) -> Void)?
    private(set) var isRunning = false

    init(deviceID: AudioDeviceID) throws {
        self.deviceID = deviceID
        var description = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        guard let component = AudioComponentFindNext(nil, &description) else { throw Failure.noComponent }
        var created: AudioUnit?
        try Self.check(AudioComponentInstanceNew(component, &created), "instantiate")
        guard let unit = created else { throw Failure.noComponent }

        var one: UInt32 = 1
        var zero: UInt32 = 0
        try Self.check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &one, 4), "enable input")
        try Self.check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &zero, 4), "disable output")
        // The whole point: the device is chosen before the unit ever opens hardware.
        var device = deviceID
        try Self.check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &device, UInt32(MemoryLayout<AudioDeviceID>.size)), "set device")

        var hardware = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        try Self.check(AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 1, &hardware, &size), "read hardware format")
        guard hardware.mSampleRate > 0,
              let client = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: hardware.mSampleRate, channels: 1, interleaved: false)
        else { throw Failure.noFormat }
        var clientDescription = client.streamDescription.pointee
        try Self.check(AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, &clientDescription, size), "set client format")

        var callback = AURenderCallbackStruct(
            inputProc: pinnedInputRenderProc,
            inputProcRefCon: nil
        )
        // The refCon is set after `self` exists; `AudioUnitSetProperty` copies the struct.
        self.clientFormat = client
        self.unit = unit
        callback.inputProcRefCon = Unmanaged.passUnretained(self).toOpaque()
        try Self.check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0, &callback, UInt32(MemoryLayout<AURenderCallbackStruct>.size)), "set input callback")
        try Self.check(AudioUnitInitialize(unit), "initialise")
    }

    func start(onBuffer: @escaping (AVAudioPCMBuffer) -> Void) throws {
        guard let unit else { throw Failure.noComponent }
        self.onBuffer = onBuffer
        try Self.check(AudioOutputUnitStart(unit), "start")
        isRunning = true
    }

    func stop() {
        guard let unit else { return }
        if isRunning { AudioOutputUnitStop(unit) }
        isRunning = false
        onBuffer = nil
        AudioUnitUninitialize(unit)
        AudioComponentInstanceDispose(unit)
        self.unit = nil
    }

    deinit { stop() }

    fileprivate func render(_ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
                            _ timestamp: UnsafePointer<AudioTimeStamp>,
                            _ bus: UInt32, _ frames: UInt32) -> OSStatus {
        guard let unit, let onBuffer,
              let buffer = AVAudioPCMBuffer(pcmFormat: clientFormat, frameCapacity: frames) else { return noErr }
        buffer.frameLength = frames
        let status = AudioUnitRender(unit, flags, timestamp, bus, frames, buffer.mutableAudioBufferList)
        if status == noErr { onBuffer(buffer) }
        return status
    }

    private static func check(_ status: OSStatus, _ step: String) throws {
        guard status == noErr else { throw Failure.status(step, status) }
    }
}

private let pinnedInputRenderProc: AURenderCallback = { refCon, flags, timestamp, bus, frames, _ in
    Unmanaged<PinnedInputUnit>.fromOpaque(refCon).takeUnretainedValue().render(flags, timestamp, bus, frames)
}
