import AppKit
import CoreAudio
import IOKit.hidsystem
import os

enum HUDKeyAction: Equatable, Sendable {
    case volume(Float), mute, brightness(Float)

    struct Key: Sendable {
        let code: Int32
        let isDown: Bool
        let isRepeat: Bool
        let action: HUDKeyAction

        init?(_ event: CGEvent) {
            guard event.type.rawValue == NSEvent.EventType.systemDefined.rawValue,
                  let key = NSEvent(cgEvent: event), key.subtype.rawValue == NX_SUBTYPE_AUX_CONTROL_BUTTONS else { return nil }
            self.init(data1: key.data1, flags: key.modifierFlags)
        }

        init?(data1: Int, flags: NSEvent.ModifierFlags) {
            let phase = (data1 >> 8) & 0xFF
            guard phase == NX_KEYDOWN || phase == NX_KEYUP else { return nil }
            code = Int32((data1 >> 16) & 0xFFFF)
            isDown = phase == NX_KEYDOWN
            isRepeat = data1 & 1 != 0
            let modifiers = flags.intersection([.shift, .option, .control, .command])
            if isDown && (modifiers.contains(.control) || modifiers.contains(.command) || modifiers == .option) { return nil }
            let step: Float = modifiers == [.option, .shift] ? 1 / 64 : 1 / 16
            switch code {
            case NX_KEYTYPE_SOUND_UP: action = .volume(step)
            case NX_KEYTYPE_SOUND_DOWN: action = .volume(-step)
            case NX_KEYTYPE_MUTE: action = .mute
            case NX_KEYTYPE_BRIGHTNESS_UP: action = .brightness(step)
            case NX_KEYTYPE_BRIGHTNESS_DOWN: action = .brightness(-step)
            default: return nil
            }
        }
    }
}

// The tap only attempts a try-lock, appends to a bounded buffer and signals a dispatch source.
final class HUDCommandBuffer: Sendable {
    struct Devices: Sendable {
        var volume = false
        var mute = false
        var brightness = false

        func supports(_ action: HUDKeyAction) -> Bool {
            switch action {
            case .volume: volume
            case .mute: mute
            case .brightness: brightness
            }
        }
    }

    struct Entry: Sendable {
        let action: HUDKeyAction
        let time: UInt64
    }

    private struct State {
        var devices = Devices()
        var audioRevision: UInt64 = 0
        var displayRevision: UInt64 = 0
        var pending: [Entry] = []
        var processingSince: UInt64?
        var stopped = false
    }

    static let maxDelay: UInt64 = 250_000_000
    private let state = OSAllocatedUnfairLock(initialState: State())

    var audioRevision: UInt64 { state.withLock { $0.audioRevision } }
    var displayRevision: UInt64 { state.withLock { $0.displayRevision } }

    func setAudio(volume: Bool, mute: Bool, ifCurrent revision: UInt64? = nil) {
        state.withLock { state in
            if let revision, revision != state.audioRevision { return }
            state.audioRevision &+= 1
            state.devices.volume = volume
            state.devices.mute = mute
            let devices = state.devices
            state.pending.removeAll { !devices.supports($0.action) }
        }
    }

    func setBrightness(_ supported: Bool, ifCurrent revision: UInt64? = nil) {
        state.withLock { state in
            if let revision, revision != state.displayRevision { return }
            state.displayRevision &+= 1
            state.devices.brightness = supported
            let devices = state.devices
            state.pending.removeAll { !devices.supports($0.action) }
        }
    }

    enum Submission: String {
        case accepted, stopped, unsupported, queueFull, deviceBusy, contended
    }

    func submit(_ action: HUDKeyAction, now: UInt64) -> Submission {
        state.withLockIfAvailable { state in
            let oldest = state.processingSince ?? state.pending.first?.time ?? now
            guard !state.stopped else { return .stopped }
            guard state.devices.supports(action) else { return .unsupported }
            guard state.pending.count < 8 else { return .queueFull }
            guard now &- oldest < Self.maxDelay else { return .deviceBusy }
            state.pending.append(Entry(action: action, time: now))
            return .accepted
        } ?? .contended
    }

    func take() -> Entry? {
        state.withLock { state in
            guard !state.stopped, !state.pending.isEmpty else { return nil }
            let next = state.pending.removeFirst()
            state.processingSince = next.time
            return next
        }
    }

    // Called on the serial device queue after potentially blocking OS queries.
    func canWrite(_ action: HUDKeyAction, now: UInt64 = DispatchTime.now().uptimeNanoseconds) -> Bool {
        state.withLock {
            guard !$0.stopped, let since = $0.processingSince, $0.devices.supports(action) else { return false }
            return now &- since < Self.maxDelay
        }
    }

    // The timer may run late under load. Check the deadline again when the driver returns.
    func stopIfOverdue(now: UInt64, completing: Bool = false) -> Bool {
        state.withLock {
            guard !$0.stopped, let since = $0.processingSince else { return false }
            if completing { $0.processingSince = nil }
            guard now >= since, now - since >= Self.maxDelay else { return false }
            $0.stopped = true
            $0.pending.removeAll()
            return true
        }
    }

    func beginWork(since time: UInt64) -> Bool {
        state.withLock {
            guard !$0.stopped else { return false }
            $0.processingSince = time
            return true
        }
    }

    var stopped: Bool { state.withLock { $0.stopped } }

    func stop() {
        state.withLock {
            $0.stopped = true
            $0.pending.removeAll()
        }
    }
}

final class HUDReplacement: @unchecked Sendable {
    static let systemMask = CGEventMask(1) << NSEvent.EventType.systemDefined.rawValue
    private let runLoop = ServiceRunLoop(name: "DisplayControl media keys")
    private let queue: DispatchQueue
    private let buffer = HUDCommandBuffer()
    private let feedback: @Sendable (LevelIndicator) -> Void
    private let started: @Sendable () -> Void
    private let ended: @Sendable (String) -> Void
    private let watchdog = DispatchSource.makeTimerSource(queue: .global(qos: .userInitiated))
    private let wake: DispatchSourceUserDataAdd
    private let audioChanged: DispatchSourceUserDataAdd
    private let displayChanged: DispatchSourceUserDataAdd
    // Accessed only by the event tap thread.
    private var port: CFMachPort?
    private var held = Set<Int32>()
    // Accessed only by the serial device queue.
    private var audioDevice: AudioObjectID?
    private var audioRoute = VolumeOutput.speaker
    private lazy var brightness = DisplayBrightness()
    private var ramp: (display: CGDirectDisplayID, value: Float, target: Float, ticks: Int, shown: Float?)?
    private var brightnessTick: DispatchWorkItem?

    init(queue: DispatchQueue, feedback: @escaping @Sendable (LevelIndicator) -> Void,
         started: @escaping @Sendable () -> Void, ended: @escaping @Sendable (String) -> Void) {
        self.queue = queue
        self.feedback = feedback
        self.started = started
        self.ended = ended
        wake = DispatchSource.makeUserDataAddSource(queue: queue)
        audioChanged = DispatchSource.makeUserDataAddSource(queue: queue)
        displayChanged = DispatchSource.makeUserDataAddSource(queue: queue)
        displayChanged.setEventHandler { [weak self] in self?.updateBrightness() }
        displayChanged.activate()
        watchdog.setEventHandler { [weak self] in self?.checkDeadline() }
        watchdog.activate()
        wake.setEventHandler { [weak self] in self?.drain() }
        audioChanged.setEventHandler { [weak self] in self?.updateAudio() }
        wake.activate()
        audioChanged.activate()
    }

    func start() {
        queue.async { [weak self] in
            guard let self else { return }
            trace("media", "initial device probe")
            updateAudio()
            updateBrightness()
            runLoop.perform { [self] in installTap() }
        }
    }

    func stop() {
        trace("media", "stopping input filter")
        buffer.stop()
        watchdog.cancel()
        wake.cancel()
        audioChanged.cancel()
        displayChanged.cancel()
        runLoop.finish { [self] in
            if let port { CFMachPortInvalidate(port) }
            port = nil
            trace("media", "input filter removed")
        }
    }

    func refreshAudio() {
        buffer.setAudio(volume: false, mute: false)
        audioChanged.add(data: 1)
    }

    func refreshBrightness() {
        buffer.setBrightness(false)
        displayChanged.add(data: 1)
    }

    private func updateAudio() {
        guard beginDeviceWork() else { return }
        defer { checkDeadline(completing: true) }
        let revision = buffer.audioRevision
        audioDevice = SystemVolume.defaultDevice()
        guard let audioDevice else {
            buffer.setAudio(volume: false, mute: false, ifCurrent: revision)
            trace("media", "no default audio output")
            return
        }
        let capabilities = SystemVolume.capabilities(on: audioDevice)
        audioRoute = SystemVolume.route(on: audioDevice)
        buffer.setAudio(volume: capabilities.volume, mute: capabilities.mute, ifCurrent: revision)
        trace("media", "audio capabilities volume=\(capabilities.volume) mute=\(capabilities.mute)")
    }

    private func updateBrightness() {
        guard beginDeviceWork() else { return }
        defer { checkDeadline(completing: true) }
        brightnessTick?.cancel()
        brightnessTick = nil
        ramp = nil
        let revision = buffer.displayRevision
        let supported = brightness?.adjustableDisplay() != nil
        buffer.setBrightness(supported, ifCurrent: revision)
        trace("media", "brightness capability supported=\(supported)")
    }

    private func installTap() {
        guard !buffer.stopped else { return }
        let callback: CGEventTapCallBack = { _, type, event, context in
            let original = Unmanaged.passUnretained(event)
            guard let context else { return original }
            let input = Unmanaged<HUDReplacement>.fromOpaque(context).takeUnretainedValue()
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                DispatchQueue.global(qos: .utility).async {
                    input.fail("macOS отключила перехват медиаклавиш.")
                }
                return original
            }
            return input.consume(event) ? nil : original
        }
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                        eventsOfInterest: Self.systemMask, callback: callback,
                                        userInfo: Unmanaged.passUnretained(self).toOpaque()) else {
            fail("Не удалось запустить перехват медиаклавиш. Проверь разрешения DisplayControl.")
            return
        }
        guard let source = CFMachPortCreateRunLoopSource(nil, tap, 0) else {
            CFMachPortInvalidate(tap)
            fail("Не удалось подключить перехват медиаклавиш.")
            return
        }
        port = tap
        CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .defaultMode)
        guard CGEvent.tapIsEnabled(tap: tap) else {
            fail("macOS не разрешила перехватывать медиаклавиши.")
            return
        }
        trace("media", "input filter registered session mask=\(Self.systemMask)")
        started()
    }

    private func consume(_ event: CGEvent) -> Bool {
        guard let key = HUDKeyAction.Key(event) else { return false }
        if !key.isDown {
            let consumed = held.remove(key.code) != nil
            DiagnosticLog.shared.record("key", "", key: .up(key.code, consumed))
            return consumed
        }
        if key.action == .mute, key.isRepeat {
            let consumed = held.contains(key.code)
            DiagnosticLog.shared.record("key", "", key: .muteRepeat(consumed))
            return consumed
        }
        let time = DispatchTime.now().uptimeNanoseconds
        let result = buffer.submit(key.action, now: time)
        DiagnosticLog.shared.record("key", "", key: .down(key.code, key.isRepeat, time, result))
        guard result == .accepted else {
            held.remove(key.code)
            return false
        }
        held.insert(key.code)
        wake.add(data: 1)
        return true
    }

    private func drain() {
        for _ in 0..<8 {
            guard let pending = buffer.take() else { return }
            guard DispatchTime.now().uptimeNanoseconds &- pending.time < HUDCommandBuffer.maxDelay else {
                fail("Устройство не ответило вовремя. Управление вернулось macOS.")
                return
            }
            trace("media", "apply id=\(pending.time) action=\(pending.action)")
            watchDeviceWork(since: pending.time)
            apply(pending.action)
            checkDeadline(completing: true)
        }
    }

    private func apply(_ action: HUDKeyAction) {
        guard !buffer.stopped else { return }
        switch action {
        case .volume(let step):
            adjustAudio(by: step)
        case .mute:
            adjustAudio(by: nil)
        case .brightness(let step):
            if var current = ramp {
                current.target = min(1, max(0, current.target + step))
                current.ticks = 6
                ramp = current
            } else {
                guard let (display, value) = brightness?.adjustableDisplay() else {
                    trace("media", "brightness failed: display unavailable; passing subsequent keys to macOS")
                    buffer.setBrightness(false)
                    return
                }
                ramp = (display, value, min(1, max(0, value + step)), 6, nil)
                scheduleBrightnessTick(after: .now())
            }
        }
    }

    private func adjustAudio(by step: Float?) {
        let action = step.map(HUDKeyAction.volume) ?? .mute
        guard let audioDevice, let level = SystemVolume.adjust(by: step, device: audioDevice, route: audioRoute,
                                                              canWrite: { buffer.canWrite(action) }) else {
            trace("media", "audio adjustment failed step=\(String(describing: step)); passing subsequent keys to macOS")
            buffer.setAudio(volume: false, mute: false)
            return
        }
        trace("media", "audio adjustment result \(level.diagnosticSummary)")
        if buffer.canWrite(action) { feedback(level) }
    }

    private func scheduleBrightnessTick(after deadline: DispatchTime) {
        let tick = DispatchWorkItem { [weak self] in self?.stepBrightness() }
        brightnessTick = tick
        queue.asyncAfter(deadline: deadline, execute: tick)
    }

    private func stepBrightness() {
        brightnessTick = nil
        guard var current = ramp, beginDeviceWork() else { return }
        defer { checkDeadline(completing: true) }
        let remaining = (current.target - current.value) / Float(current.ticks)
        current.value = current.ticks == 1 ? current.target : current.value + remaining
        let action = HUDKeyAction.brightness(remaining)
        guard brightness?.write(current.value, to: current.display, canWrite: { buffer.canWrite(action) }) == true else {
            trace("media", "brightness write failed; passing subsequent keys to macOS")
            ramp = nil
            buffer.setBrightness(false)
            return
        }
        guard buffer.canWrite(action) else { ramp = nil; return }
        if current.shown != current.target {
            let level = DisplayBrightness.indicator(current.target)
            trace("media", "brightness adjustment result \(level.diagnosticSummary)")
            feedback(level)
            current.shown = current.target
        }
        if current.ticks == 1 {
            ramp = nil
        } else {
            current.ticks -= 1
            ramp = current
            scheduleBrightnessTick(after: .now() + .milliseconds(16))
        }
    }

    private func beginDeviceWork() -> Bool {
        let now = DispatchTime.now().uptimeNanoseconds
        guard buffer.beginWork(since: now) else { return false }
        watchDeviceWork(since: now)
        return true
    }

    private func watchDeviceWork(since time: UInt64) {
        watchdog.schedule(deadline: DispatchTime(uptimeNanoseconds: time + HUDCommandBuffer.maxDelay))
    }

    private func checkDeadline(completing: Bool = false) {
        if buffer.stopIfOverdue(now: DispatchTime.now().uptimeNanoseconds, completing: completing) {
            fail("Устройство не ответило вовремя. Управление вернулось macOS.")
        }
    }

    private func fail(_ message: String) {
        trace("media", "filter failure: \(message)")
        stop()
        ended(message)
    }
}
