import Foundation
import CoreAudio
import AVFoundation

public struct AudioInputChannelOption: Identifiable, Hashable, Sendable {
    public let id: Int
    public let channelOffset: Int
    public let name: String
    public let isStereo: Bool

    public init(id: Int, channelOffset: Int, name: String, isStereo: Bool) {
        self.id = id
        self.channelOffset = channelOffset
        self.name = name
        self.isStereo = isStereo
    }
}

public struct AudioDeviceOption: Identifiable, Hashable, Sendable {
    public let id: AudioDeviceID
    public let name: String
    public let uid: String?

    public init(id: AudioDeviceID, name: String, uid: String? = nil) {
        self.id = id
        self.name = name
        self.uid = uid
    }
}

public final class AudioDeviceManager: ObservableObject {
    private static let savedInputDeviceUIDKey = "MyDAW.inputDeviceUID"
    private static let savedOutputDeviceUIDKey = "MyDAW.outputDeviceUID"
    private static let savedBufferFrameSizeKey = "MyDAW.bufferFrameSize"

    @Published public var deviceName: String = String(localized: "Default Audio Interface")
    @Published public var availableMonoChannels: [AudioInputChannelOption] = []
    @Published public var availableStereoChannels: [AudioInputChannelOption] = []
    @Published public var hardwareInputChannelCount: Int = 2
    @Published public var hardwareSampleRate: Double = 48000.0
    @Published public var bufferFrameSize: Int = 1024
    @Published public var inputDevices: [AudioDeviceOption] = []
    @Published public var outputDevices: [AudioDeviceOption] = []
    @Published public var selectedInputDeviceID: AudioDeviceID = 0
    @Published public var selectedOutputDeviceID: AudioDeviceID = 0

    public init() {
        refreshHardwareInfo()
    }

    public func refreshHardwareInfo() {
        let devices = allAudioDevices()
        inputDevices = devices.filter { hasChannels($0.id, scope: kAudioDevicePropertyScopeInput) }
        outputDevices = devices.filter { hasChannels($0.id, scope: kAudioDevicePropertyScopeOutput) }
        if let savedInputUID = UserDefaults.standard.string(forKey: Self.savedInputDeviceUIDKey),
           let savedInputDevice = inputDevices.first(where: { $0.uid == savedInputUID }) {
            selectedInputDeviceID = savedInputDevice.id
        } else {
            selectedInputDeviceID = defaultDevice(selector: kAudioHardwarePropertyDefaultInputDevice)
        }
        if let savedOutputUID = UserDefaults.standard.string(forKey: Self.savedOutputDeviceUIDKey),
           let savedOutputDevice = outputDevices.first(where: { $0.uid == savedOutputUID }) {
            selectedOutputDeviceID = savedOutputDevice.id
        } else {
            selectedOutputDeviceID = defaultDevice(selector: kAudioHardwarePropertyDefaultOutputDevice)
        }
        persistSelectedDevices()

        var detectedName = String(localized: "Default Input")
        var detectedChannels = 2
        var detectedSampleRate = 48000.0

        if selectedInputDeviceID != 0 {
            // Get Device Name
            var nameSize = UInt32(256)
            var cName = [CChar](repeating: 0, count: 256)
            var nameAddress = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceName,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            if AudioObjectGetPropertyData(selectedInputDeviceID, &nameAddress, 0, nil, &nameSize, &cName) == noErr {
                let str = String(cString: cName)
                if !str.isEmpty {
                    detectedName = str
                }
            }

            // Get Input Stream Channel Count
            var streamAddress = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyStreamConfiguration,
                mScope: kAudioDevicePropertyScopeInput,
                mElement: kAudioObjectPropertyElementMain
            )
            var streamSize: UInt32 = 0
            if AudioObjectGetPropertyDataSize(selectedInputDeviceID, &streamAddress, 0, nil, &streamSize) == noErr && streamSize > 0 {
                let bufferListPtr = UnsafeMutablePointer<AudioBufferList>.allocate(capacity: Int(streamSize))
                defer { bufferListPtr.deallocate() }
                if AudioObjectGetPropertyData(selectedInputDeviceID, &streamAddress, 0, nil, &streamSize, bufferListPtr) == noErr {
                    let numBuffers = Int(bufferListPtr.pointee.mNumberBuffers)
                    var count = 0
                    withUnsafePointer(to: &bufferListPtr.pointee.mBuffers) { ptr in
                        for i in 0..<numBuffers {
                            count += Int(ptr.advanced(by: i).pointee.mNumberChannels)
                        }
                    }
                    if count > 0 {
                        detectedChannels = count
                    }
                }
            }

            // Get Sample Rate
            var srSize = UInt32(MemoryLayout<Float64>.size)
            var srAddress = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyNominalSampleRate,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var sr: Float64 = 48000.0
            if AudioObjectGetPropertyData(selectedInputDeviceID, &srAddress, 0, nil, &srSize, &sr) == noErr {
                detectedSampleRate = Double(sr)
            }
        }

        self.deviceName = detectedName
        self.hardwareInputChannelCount = detectedChannels
        self.hardwareSampleRate = detectedSampleRate
        self.bufferFrameSize = readBufferFrameSize(for: selectedInputDeviceID) ?? 1024

        // Build Mono Channel list
        var monoList: [AudioInputChannelOption] = []
        for i in 0..<detectedChannels {
            monoList.append(
                AudioInputChannelOption(
                    id: i,
                    channelOffset: i,
                    name: String(localized: "Input \(i + 1)"),
                    isStereo: false
                )
            )
        }
        self.availableMonoChannels = monoList

        // Build Stereo Channel list
        var stereoList: [AudioInputChannelOption] = []
        for i in stride(from: 0, to: max(1, detectedChannels - 1), by: 2) {
            stereoList.append(
                AudioInputChannelOption(
                    id: i,
                    channelOffset: i,
                    name: String(localized: "Input \(i + 1)-\(i + 2)"),
                    isStereo: true
                )
            )
        }
        if stereoList.isEmpty {
            stereoList.append(
                AudioInputChannelOption(
                    id: 0,
                    channelOffset: 0,
                    name: String(localized: "Input 1-2"),
                    isStereo: true
                )
            )
        }
        self.availableStereoChannels = stereoList
    }

    public func channels(for mode: ChannelMode) -> [AudioInputChannelOption] {
        switch mode {
        case .mono:
            return availableMonoChannels
        case .stereo:
            return availableStereoChannels
        }
    }

    public func persistSelectedDevices() {
        if let inputUID = deviceUID(for: selectedInputDeviceID) {
            UserDefaults.standard.set(inputUID, forKey: Self.savedInputDeviceUIDKey)
        }
        if let outputUID = deviceUID(for: selectedOutputDeviceID) {
            UserDefaults.standard.set(outputUID, forKey: Self.savedOutputDeviceUIDKey)
        }
    }

    public func setSelectedDeviceIDs(input: AudioDeviceID, output: AudioDeviceID) {
        selectedInputDeviceID = input
        selectedOutputDeviceID = output
        persistSelectedDevices()
    }

    public func setBufferFrameSize(_ frameCount: Int) -> Bool {
        let clampedFrameCount = max(128, min(4096, frameCount))
        let inputDevice = defaultDevice(selector: kAudioHardwarePropertyDefaultInputDevice)
        let outputDevice = defaultDevice(selector: kAudioHardwarePropertyDefaultOutputDevice)
        var succeeded = false

        for deviceID in Set([inputDevice, outputDevice]).filter({ $0 != 0 }) {
            var value = UInt32(clampedFrameCount)
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyBufferFrameSize,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            let status = AudioObjectSetPropertyData(
                deviceID,
                &address,
                0,
                nil,
                UInt32(MemoryLayout<UInt32>.size),
                &value
            )
            succeeded = succeeded || status == noErr
        }

        if succeeded {
            bufferFrameSize = clampedFrameCount
            UserDefaults.standard.set(clampedFrameCount, forKey: Self.savedBufferFrameSizeKey)
        }
        return succeeded
    }

    /// The device buffer size is a per-process request that Core Audio drops
    /// when MyDAW quits, so the saved size is set again at every launch.
    /// Call after the engine is bound to its devices (they are the defaults).
    @discardableResult
    public func restoreSavedBufferFrameSize() -> Bool {
        guard let saved = UserDefaults.standard.object(forKey: Self.savedBufferFrameSizeKey) as? Int else {
            return false
        }
        return setBufferFrameSize(saved)
    }

    private func defaultDevice(selector: AudioObjectPropertySelector) -> AudioDeviceID {
        var deviceID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        _ = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &deviceID
        )
        return deviceID
    }

    private func allAudioDevices() -> [AudioDeviceOption] {
        var size: UInt32 = 0
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr else {
            return []
        }
        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var ids = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids) == noErr else {
            return []
        }
        return ids.map { AudioDeviceOption(id: $0, name: deviceName(for: $0), uid: deviceUID(for: $0)) }
    }

    private func deviceUID(for deviceID: AudioDeviceID) -> String? {
        guard deviceID != 0 else { return nil }
        var size: UInt32 = 0
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size) == noErr else { return nil }
        var uid: Unmanaged<CFString>?
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &uid) == noErr,
              let uid else { return nil }
        return uid.takeUnretainedValue() as String
    }

    private func deviceName(for deviceID: AudioDeviceID) -> String {
        var nameSize = UInt32(256)
        var cName = [CChar](repeating: 0, count: 256)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &nameSize, &cName) == noErr else {
            return String(localized: "Audio Device \(deviceID)")
        }
        return String(cString: cName)
    }

    private func hasChannels(_ deviceID: AudioDeviceID, scope: AudioObjectPropertyScope) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size) == noErr, size > 0 else { return false }
        let bufferListPtr = UnsafeMutablePointer<AudioBufferList>.allocate(capacity: Int(size))
        defer { bufferListPtr.deallocate() }
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, bufferListPtr) == noErr else { return false }
        let count = Int(bufferListPtr.pointee.mNumberBuffers)
        var channels = 0
        withUnsafePointer(to: &bufferListPtr.pointee.mBuffers) { ptr in
            for index in 0..<count {
                channels += Int(ptr.advanced(by: index).pointee.mNumberChannels)
            }
        }
        return channels > 0
    }

    private func readBufferFrameSize(for deviceID: AudioDeviceID) -> Int? {
        guard deviceID != 0 else { return nil }
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyBufferFrameSize,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &value) == noErr else {
            return nil
        }
        return Int(value)
    }
}

/// Keeps the engine's start away from changes of the device list (devices
/// coming or going, and the aggregates AVAudioEngine makes when the default
/// devices change). macOS passes such a change on to every plug-in running in
/// a process of its own; while one of them is being allocated or taken down,
/// the two wait for each other's lock and MyDAW hangs for good.
enum AudioDeviceListWatch {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var lastChange: TimeInterval = -.infinity
    /// Never the main queue, which waits in `waitUntilQuiet`.
    private static let queue = DispatchQueue(label: "MyDAW.device-list")

    private static let listening: Void = {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue) { @Sendable _, _ in
            noteChange()
        }
    }()

    static func start() { _ = listening }

    /// Also called where MyDAW changes the default devices: what macOS makes
    /// of it arrives a little later.
    static func noteChange() {
        lock.withLock { lastChange = ProcessInfo.processInfo.systemUptime }
    }

    /// Returns once nothing has changed for a moment; at once normally, and
    /// in any case after two seconds.
    static func waitUntilQuiet() {
        start()
        let deadline = ProcessInfo.processInfo.systemUptime + 2
        while true {
            let now = ProcessInfo.processInfo.systemUptime
            let rest = lock.withLock { lastChange } + 0.3 - now
            guard rest > 0, now < deadline else { return }
            Thread.sleep(forTimeInterval: min(rest, deadline - now))
        }
    }
}
