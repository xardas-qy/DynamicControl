import AppKit
import AudioToolbox
import CoreAudio
import Darwin

enum VolumeOutput: Sendable {
    case speaker
    case headphones

    // kIOAudioSelectorControlSelectionValueHeadphones ('hdpn'), from IOAudioTypes.h.
    private static let headphonesSource: UInt32 = 0x6864706e

    static func identify(source: UInt32?, terminals: [UInt32], name: String = "") -> Self {
        if source == headphonesSource
            || source == kAudioStreamTerminalTypeHeadphones
            || terminals.contains(kAudioStreamTerminalTypeHeadphones) {
            return .headphones
        }
        let markers = ["airpods", "earpods", "headphone", "headset", "earbud", "earphone", "buds",
                       "наушник", "гарнитур", "powerbeats", "beats fit pro", "beats studio", "beats solo",
                       "quietcomfort", "wh-1000", "wf-1000"]
        return markers.contains(where: name.localizedCaseInsensitiveContains) ? .headphones : .speaker
    }

    func indicator(level: Float, muted: Bool) -> LevelIndicator {
        let title: String
        let symbol: String
        switch self {
        case .headphones:
            title = "Громкость наушников"
            symbol = "headphones"
        case .speaker:
            title = "Громкость"
            symbol = muted || level == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill"
        }
        return LevelIndicator(control: .volume, title: title, symbol: symbol, value: level, muted: muted)
    }
}

enum SystemVolume {
    private static let output = kAudioObjectPropertyScopeOutput
    private static let main = kAudioObjectPropertyElementMain
    fileprivate static let system = AudioObjectID(kAudioObjectSystemObject)
    fileprivate static let defaultOutput = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: main
    )

    private static let mute = addressOf(kAudioDevicePropertyMute)

    static func capabilities(on device: AudioObjectID) -> (volume: Bool, mute: Bool) {
        let volumeWritable = volumeControl(on: device) != nil
        let muteWritable = isSettable(device, mute) && (volumeWritable || volume(on: device) != nil)
        return (volumeWritable, muteWritable)
    }

    static func current(on device: AudioObjectID, route: VolumeOutput) -> LevelIndicator? {
        guard let (_, value) = volumeControl(on: device) else { return nil }
        return route.indicator(level: value, muted: read(UInt32(0), from: device, address: mute) == 1)
    }

    static func adjust(by adjustment: LevelAdjustment?, device: AudioObjectID, route: VolumeOutput,
                       canWrite: () -> Bool) -> LevelIndicator? {
        // A slow driver may return after a lock, route change or watchdog timeout.
        // Never hold the buffer lock across a call to CoreAudio.
        func valid() -> Bool { defaultDevice() == device && canWrite() }
        guard canWrite() else { return nil }
        let muteValue = read(UInt32(0), from: device, address: mute)
        let target: Float
        let muted: Bool
        if let adjustment {
            guard let (address, current) = volumeControl(on: device), valid() else { return nil }
            target = adjustment.target(from: current)
            guard target == current || write(target, to: device, at: address) else { return nil }
            if muteValue == 1 {
                guard valid(), write(UInt32(0), to: device, at: mute) else { return nil }
            }
            muted = false
        } else {
            guard let muteValue, muteValue <= 1, isSettable(device, mute),
                  let current = volume(on: device), valid() else { return nil }
            target = current
            muted = muteValue == 0
            guard write(UInt32(muted ? 1 : 0), to: device, at: mute) else { return nil }
        }
        guard canWrite() else { return nil }
        let level = volume(on: device) ?? target
        return route.indicator(level: level, muted: muted)
    }

    private static func volumeControl(on device: AudioObjectID) -> (AudioObjectPropertyAddress, Float)? {
        for selector in volumeSelectors {
            let address = addressOf(selector)
            if isSettable(device, address),
               let level = read(Float(0), from: device, address: address), level.isFinite {
                return (address, min(1, max(0, level)))
            }
        }
        return nil
    }

    private static func isSettable(_ device: AudioObjectID, _ address: AudioObjectPropertyAddress) -> Bool {
        var address = address
        var result = DarwinBoolean(false)
        return AudioObjectIsPropertySettable(device, &address, &result) == noErr && result.boolValue
    }

    private static func write<Value>(_ value: Value, to device: AudioObjectID, at address: AudioObjectPropertyAddress) -> Bool {
        var address = address
        var value = value
        return withUnsafeBytes(of: &value) { buffer in
            let status = AudioObjectSetPropertyData(device, &address, 0, nil, UInt32(buffer.count), buffer.baseAddress!)
            if status != noErr { trace("audio", "write failed selector=\(address.mSelector) status=\(status)") }
            return status == noErr
        }
    }
    static func defaultDevice() -> AudioObjectID? {
        guard let device = read(AudioObjectID(0), from: system, address: defaultOutput),
              device != kAudioObjectUnknown else { return nil }
        return device
    }

    static func route(on device: AudioObjectID) -> VolumeOutput {
        let source = read(UInt32(0), from: device, address: addressOf(kAudioDevicePropertyDataSource))
        let terminalAddress = AudioObjectPropertyAddress(
            mSelector: kAudioStreamPropertyTerminalType, mScope: kAudioObjectPropertyScopeGlobal, mElement: main
        )
        let terminals = streams(on: device).compactMap { read(UInt32(0), from: $0, address: terminalAddress) }
        let technicalRoute = VolumeOutput.identify(source: source, terminals: terminals)
        if technicalRoute == .headphones { return technicalRoute }

        let transport = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType, mScope: kAudioObjectPropertyScopeGlobal, mElement: main
        )
        let eligibleTransports = [kAudioDeviceTransportTypeBuiltIn, kAudioDeviceTransportTypeBluetooth,
                                  kAudioDeviceTransportTypeBluetoothLE, kAudioDeviceTransportTypeUSB]
        guard let kind = read(UInt32(0), from: device, address: transport), eligibleTransports.contains(kind) else {
            return .speaker
        }
        let names = [kAudioObjectPropertyName, kAudioObjectPropertyModelName]
            .compactMap { deviceString($0, on: device) }.joined(separator: " ")
        return VolumeOutput.identify(source: nil, terminals: [], name: names)
    }

    private static func streams(on device: AudioObjectID) -> [AudioStreamID] {
        var address = addressOf(kAudioDevicePropertyStreams)
        var size: UInt32 = 0
        let stride = UInt32(MemoryLayout<AudioStreamID>.stride)
        guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr,
              size >= stride, size <= stride * 64, size % stride == 0 else { return [] }
        var values = [AudioStreamID](repeating: 0, count: Int(size / stride))
        let status = values.withUnsafeMutableBytes { bytes in
            AudioObjectGetPropertyData(device, &address, 0, nil, &size, bytes.baseAddress!)
        }
        return status == noErr ? Array(values.prefix(Int(size / stride))) : []
    }

    private static func deviceString(_ selector: AudioObjectPropertySelector, on device: AudioObjectID) -> String? {
        let address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: main)
        guard let reference = read(nil as Unmanaged<CFString>?, from: device, address: address) ?? nil else { return nil }
        return reference.takeRetainedValue() as String
    }

    private static let volumeSelectors = [kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioDevicePropertyVolumeScalar]

    private static func volume(on device: AudioObjectID) -> Float32? {
        for selector in volumeSelectors {
            let address = addressOf(selector)
            if let level = read(Float32(0), from: device, address: address), level.isFinite {
                return min(1, max(0, level))
            }
        }
        return nil
    }

    fileprivate static func addressOf(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: output, mElement: main)
    }

    private static func read<Value>(
        _ initialValue: Value, from device: AudioObjectID, address: AudioObjectPropertyAddress
    ) -> Value? {
        var address = address
        var value = initialValue
        var size = UInt32(MemoryLayout<Value>.size)
        let status = withUnsafeMutableBytes(of: &value) { buffer in
            AudioObjectGetPropertyData(device, &address, 0, nil, &size, buffer.baseAddress!)
        }
        return status == noErr && size == MemoryLayout<Value>.size ? value : nil
    }

}

// HAL notifications and the registered-device state both live on this queue.
final class VolumeOutputMonitor: @unchecked Sendable {
    private let queue = DispatchQueue(label: "DisplayControl audio output", qos: .utility)
    private let changed: @Sendable () -> Void
    private let publish: @Sendable (VolumeOutput) -> Void
    private var observing = false
    private var device: AudioObjectID?
    private var lastOutput: VolumeOutput?
    private var selectors: [AudioObjectPropertySelector] = []
    private lazy var listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.reload() }

    init(changed: @escaping @Sendable () -> Void, publish: @escaping @Sendable (VolumeOutput) -> Void) {
        self.changed = changed
        self.publish = publish
    }

    func start() {
        queue.async { [self] in
            var address = SystemVolume.defaultOutput
            observing = AudioObjectAddPropertyListenerBlock(SystemVolume.system, &address, queue, listener) == noErr
            reload(notify: false)
        }
    }

    func stop() {
        queue.async { [self] in
            observeDevice(nil)
            guard observing else { return }
            observing = false
            var address = SystemVolume.defaultOutput
            AudioObjectRemovePropertyListenerBlock(SystemVolume.system, &address, queue, listener)
        }
    }

    private func reload(notify: Bool = true) {
        guard observing else { return }
        if notify { changed() }
        let output = SystemVolume.defaultDevice()
        if output != device { observeDevice(output) }
        let route = output.map { SystemVolume.route(on: $0) }
        guard route != lastOutput else { return }
        lastOutput = route
        if let route { publish(route) }
    }

    private func observeDevice(_ next: AudioObjectID?) {
        if let device {
            for selector in selectors {
                var address = SystemVolume.addressOf(selector)
                AudioObjectRemovePropertyListenerBlock(device, &address, queue, listener)
            }
        }
        selectors.removeAll()
        device = next
        guard let next else { return }
        for selector in [kAudioDevicePropertyDataSource, kAudioDevicePropertyJackIsConnected, kAudioDevicePropertyStreams] {
            var address = SystemVolume.addressOf(selector)
            if AudioObjectHasProperty(next, &address),
               AudioObjectAddPropertyListenerBlock(next, &address, queue, listener) == noErr {
                selectors.append(selector)
            }
        }
    }
}

final class DisplayBrightness {
    private typealias GetBrightness = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    private typealias SetBrightness = @convention(c) (CGDirectDisplayID, Float) -> Int32

    private let library: UnsafeMutableRawPointer
    private let getBrightness: GetBrightness
    private let setBrightness: SetBrightness

    init?() {
        let path = "/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices"
        guard let library = dlopen(path, RTLD_LAZY | RTLD_LOCAL) else { return nil }
        guard let getter = dlsym(library, "DisplayServicesGetBrightness"),
              let setter = dlsym(library, "DisplayServicesSetBrightness") else {
            dlclose(library)
            return nil
        }
        self.library = library
        getBrightness = unsafeBitCast(getter, to: GetBrightness.self)
        setBrightness = unsafeBitCast(setter, to: SetBrightness.self)
    }

    deinit { dlclose(library) }

    private static func builtInDisplay() -> CGDirectDisplayID? {
        var displays = [CGDirectDisplayID](repeating: 0, count: 32)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(UInt32(displays.count), &displays, &count) == .success else { return nil }
        return displays.prefix(Int(count)).first(where: { CGDisplayIsBuiltin($0) != 0 })
    }

    private func read(_ display: CGDirectDisplayID) -> Float? {
        var value: Float = 0
        guard getBrightness(display, &value) == 0, value.isFinite, (0...1).contains(value) else { return nil }
        return value
    }

    static func indicator(_ value: Float) -> LevelIndicator {
        return LevelIndicator(control: .brightness, title: "Яркость", symbol: "sun.max.fill", value: value)
    }

    func adjustableDisplay() -> (CGDirectDisplayID, Float)? {
        guard let display = Self.builtInDisplay(), CGDisplayIsActive(display) != 0,
              let value = read(display) else { return nil }
        return (display, value)
    }

    func write(_ value: Float, to display: CGDirectDisplayID, canWrite: () -> Bool) -> Bool {
        guard CGDisplayIsActive(display) != 0 else {
            trace("brightness", "display no longer active")
            return false
        }
        guard canWrite() else { return false }
        let status = setBrightness(display, value)
        if status != 0 { trace("brightness", "write failed status=\(status)") }
        return status == 0
    }
}
