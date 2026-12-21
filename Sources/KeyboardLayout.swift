import AppKit
import Carbon
import IOKit.hid
import os

struct KeyboardLayout: Equatable, Sendable {
    let id: String
    let abbreviation: String

    static func next(after id: String, in layouts: [Self]) -> Self? {
        guard layouts.count > 1, let index = layouts.firstIndex(where: { $0.id == id }) else { return nil }
        return layouts[(index + 1) % layouts.count]
    }
}

struct KeyboardLayoutChange: Equatable, Sendable {
    let previous: KeyboardLayout
    let selected: KeyboardLayout
}

/// A short, standalone press. No timer is required while the key is held.
struct FnTap {
    private var pressedAt: TimeInterval?
    private var modifiersAtPress = false
    private var otherActivityAt: TimeInterval?

    mutating func press(at time: TimeInterval, modifiersHeld: Bool) {
        guard pressedAt == nil else { return }
        pressedAt = time
        modifiersAtPress = modifiersHeld
    }

    mutating func otherKeyActivity(at time: TimeInterval) {
        guard let pressedAt, time >= pressedAt else { return }
        otherActivityAt = min(otherActivityAt ?? time, time)
    }

    mutating func release(at time: TimeInterval, modifiersHeld: Bool) -> Bool {
        defer { self = FnTap() }
        guard let pressedAt, !modifiersAtPress, !modifiersHeld else { return false }
        if let otherActivityAt, otherActivityAt <= time { return false }
        return (0...0.45).contains(time - pressedAt)
    }
}

private func keyboardUptime() -> TimeInterval {
    HIDClock.seconds(mach_absolute_time())
}

private enum HIDClock {
    private static let scale: Double = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return Double(info.numer) / Double(info.denom) / 1_000_000_000
    }()

    static func seconds(_ ticks: UInt64) -> TimeInterval { Double(ticks) * scale }
}

/// Non-exclusive HID observation on its own run loop. Ordinary keys only cancel an in-progress
/// Fn tap; their values are never retained, forwarded, interpreted as text, or logged.
private final class FnMonitor: @unchecked Sendable {
    enum Status: Sendable { case ready, waitingForDevice, failed(String) }
    private static let fnPage = 0xff
    private static let fnUsage = 0x03
    private static let modifiers: CGEventFlags = [.maskCommand, .maskControl, .maskAlternate, .maskShift]
    private let runLoop = ServiceRunLoop(name: "DisplayControl Fn observer")
    private let stopped = OSAllocatedUnfairLock(initialState: false)
    private let taps: AsyncStream<TimeInterval>.Continuation
    private let ready: @Sendable (Status) -> Void
    // Confined to the HID run loop.
    private var manager: IOHIDManager?
    private var open = false
    private var devicesWithFn: Set<IOHIDDevice> = []
    private var tap = FnTap()
    private var pressedDevice: IOHIDDevice?

    init(taps: AsyncStream<TimeInterval>.Continuation, ready: @escaping @Sendable (Status) -> Void) {
        self.taps = taps
        self.ready = ready
    }

    func start() { runLoop.perform { [self] in install() } }

    func stop(completion: @escaping @Sendable () -> Void) {
        stopped.withLock { $0 = true }
        taps.finish()
        runLoop.finish { [self] in
            uninstall()
            completion()
        }
    }

    private func install() {
        guard !stopped.withLock({ $0 }) else { return }
        let options = IOOptionBits(kIOHIDOptionsTypeNone)
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, options)
        self.manager = manager
        let devices = [
            [kIOHIDDeviceUsagePageKey: 0x01, kIOHIDDeviceUsageKey: 0x06],
            [kIOHIDDeviceUsagePageKey: Self.fnPage, kIOHIDDeviceUsageKey: Self.fnUsage]
        ]
        let fnElement = [kIOHIDElementUsagePageKey: Self.fnPage, kIOHIDElementUsageKey: Self.fnUsage]
        IOHIDManagerSetDeviceMatchingMultiple(manager, devices as CFArray)
        IOHIDManagerSetInputValueMatchingMultiple(manager, [
            fnElement,
            [kIOHIDElementUsagePageKey: 0x07], // keyboard activity cancels Fn shortcuts
            [kIOHIDElementUsagePageKey: 0x0c]  // consumer/media keys
        ] as CFArray)
        let context = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterInputValueCallback(manager, { context, status, _, value in
            guard status == kIOReturnSuccess, let context else { return }
            Unmanaged<FnMonitor>.fromOpaque(context).takeUnretainedValue().receive(value)
        }, context)
        IOHIDManagerRegisterDeviceMatchingCallback(manager, { context, status, _, device in
            guard status == kIOReturnSuccess, let context else { return }
            Unmanaged<FnMonitor>.fromOpaque(context).takeUnretainedValue().deviceAdded(device)
        }, context)
        IOHIDManagerRegisterDeviceRemovalCallback(manager, { context, _, _, device in
            guard let context else { return }
            let monitor = Unmanaged<FnMonitor>.fromOpaque(context).takeUnretainedValue()
            monitor.tap = FnTap()
            monitor.pressedDevice = nil
            if monitor.devicesWithFn.remove(device) != nil { monitor.reportDevices() }
        }, context)
        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
        let status = IOHIDManagerOpen(manager, options)
        guard status == kIOReturnSuccess else {
            trace("language", "HID observer open failed status=\(status)")
            ready(.failed("Не удалось открыть клавиатуру. Проверь «Мониторинг ввода»."))
            return
        }
        open = true
        for device in IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice> ?? [] {
            deviceAdded(device, report: false)
        }
        reportDevices()
    }

    private func deviceAdded(_ device: IOHIDDevice, report: Bool = true) {
        let matching = [kIOHIDElementUsagePageKey: Self.fnPage, kIOHIDElementUsageKey: Self.fnUsage]
        let elements = IOHIDDeviceCopyMatchingElements(device, matching as CFDictionary,
                                                       IOOptionBits(kIOHIDOptionsTypeNone)) as? [IOHIDElement]
        if elements?.isEmpty == false, devicesWithFn.insert(device).inserted, report { reportDevices() }
    }

    private func reportDevices() {
        guard open else { return }
        if devicesWithFn.isEmpty {
            trace("language", "waiting for Fn HID device")
            ready(.waitingForDevice)
        } else {
            trace("language", "non-exclusive HID observer ready devices=\(devicesWithFn.count)")
            ready(.ready)
        }
    }

    private func uninstall() {
        guard let manager else { return }
        IOHIDManagerUnscheduleFromRunLoop(manager, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
        IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        self.manager = nil
        devicesWithFn.removeAll()
        open = false
        tap = FnTap()
        pressedDevice = nil
        trace("language", "HID observer stopped")
    }

    private func receive(_ value: IOHIDValue) {
        let element = IOHIDValueGetElement(value)
        let page = IOHIDElementGetUsagePage(element)
        let usage = IOHIDElementGetUsage(element)
        guard page == Self.fnPage, usage == Self.fnUsage else {
            // Ignore rollover/reserved keyboard values.
            if pressedDevice != nil, page != 0x07 || usage > 3 {
                tap.otherKeyActivity(at: HIDClock.seconds(IOHIDValueGetTimeStamp(value)))
            }
            return
        }
        guard !stopped.withLock({ $0 }) else { return }
        let device = IOHIDElementGetDevice(element)
        let now = keyboardUptime()
        let timestamp = HIDClock.seconds(IOHIDValueGetTimeStamp(value))
        let time = timestamp > 0 && timestamp <= now ? timestamp : now
        let modified = !CGEventSource.flagsState(.combinedSessionState).intersection(Self.modifiers).isEmpty
        if IOHIDValueGetIntegerValue(value) != 0 {
            if let pressedDevice {
                if !CFEqual(pressedDevice, device) { tap.otherKeyActivity(at: time) }
                return
            }
            pressedDevice = device
            tap.press(at: time, modifiersHeld: modified)
        } else {
            guard let pressedDevice, CFEqual(pressedDevice, device) else { return }
            self.pressedDevice = nil
            let accepted = tap.release(at: time, modifiersHeld: modified) && now - time < 0.2
            trace("language", String(format: "Fn release accepted=%@ hid_delay_ms=%.2f", String(accepted), (now - time) * 1000))
            guard accepted else { return }
            if case .dropped = taps.yield(time) { trace("language", "stale Fn tap coalesced") }
        }
    }
}

@MainActor
final class KeyboardLayoutModule: NSObject, NotchModule {
    private var monitor: FnMonitor?
    private var reader: Task<Void, Never>?
    private var publish: ((NotchEvent) -> Void)?
    private var generation = 0
    private var closingMonitor = false
    private var reconnectAfterClose = false
    private(set) var isActive = false
    private(set) var status = "Выключено"
    private var sources: [(layout: KeyboardLayout, source: TISInputSource)] = []
    private var pending: (change: KeyboardLayoutChange, releasedAt: TimeInterval)?
    private var confirmation: Task<Void, Never>?
    var statusChanged: (() -> Void)?

    // Read the same preference displayed by Keyboard settings. Never change it automatically.
    private static func nativeActionDisabled() -> Bool {
        let value = CFPreferencesCopyAppValue("AppleFnUsageType" as CFString, "com.apple.HIToolbox" as CFString)
        return (value as? NSNumber)?.intValue == 0
    }

    func start(publish: @escaping (NotchEvent) -> Void) {
        if self.publish == nil {
            self.publish = publish
            let center = DistributedNotificationCenter.default()
            center.addObserver(self, selector: #selector(selectedSourceChanged(_:)),
                               name: Notification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String), object: nil)
            center.addObserver(self, selector: #selector(availableSourcesChanged(_:)),
                               name: Notification.Name(kTISNotifyEnabledKeyboardInputSourcesChanged as String), object: nil)
        }
        connect()
    }

    func connect() {
        guard publish != nil else { return }
        if closingMonitor {
            reconnectAfterClose = true
            setStatus("Подключение клавиатуры…")
            return
        }
        CFPreferencesAppSynchronize("com.apple.HIToolbox" as CFString)
        guard Self.nativeActionDisabled() else {
            disconnect()
            setStatus("В настройках клавиатуры выбери Do Nothing для Fn.")
            return
        }
        guard CGPreflightListenEventAccess() else {
            disconnect()
            setStatus("Нужен доступ «Мониторинг ввода».")
            return
        }
        guard monitor == nil else { return }
        reloadSources()
        guard sources.count > 1 else {
            setStatus("Нужны две или больше обычных раскладок клавиатуры.")
            return
        }
        setStatus("Подключение клавиатуры…")
        let version = generation
        let (stream, continuation) = AsyncStream<TimeInterval>.makeStream(bufferingPolicy: .bufferingNewest(2))
        reader = Task { [weak self] in
            for await releasedAt in stream {
                guard let self, self.generation == version, !Task.isCancelled else { return }
                self.switchLayout(releasedAt: releasedAt)
            }
        }
        let next = FnMonitor(taps: continuation) { [weak self] status in
            DispatchQueue.main.async {
                guard let self, self.generation == version else { return }
                switch status {
                case .ready:
                    self.isActive = true
                    self.setStatus("Активно")
                case .waitingForDevice:
                    self.isActive = false
                    self.setStatus("Ожидание клавиатуры с Fn…")
                case .failed(let message):
                    self.disconnect()
                    self.setStatus(message)
                }
            }
        }
        monitor = next
        next.start()
    }

    func stop() {
        publish = nil
        reconnectAfterClose = false
        DistributedNotificationCenter.default().removeObserver(self)
        disconnect()
        sources = []
        setStatus("Выключено")
    }

    private func disconnect() {
        generation &+= 1
        if let monitor {
            closingMonitor = true
            monitor.stop { [weak self] in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.closingMonitor = false
                    if self.reconnectAfterClose {
                        self.reconnectAfterClose = false
                        self.connect()
                    }
                }
            }
        }
        monitor = nil
        reader?.cancel()
        reader = nil
        isActive = false
        pending = nil
        confirmation?.cancel()
        confirmation = nil
    }

    private func setStatus(_ text: String) {
        if status != text { trace("language", "status \(text)") }
        status = text
        statusChanged?()
    }

    private func property(_ source: TISInputSource, _ key: CFString) -> AnyObject? {
        guard let value = TISGetInputSourceProperty(source, key) else { return nil }
        return Unmanaged<AnyObject>.fromOpaque(value).takeUnretainedValue()
    }

    private func reloadSources() {
        let filters = [kTISPropertyInputSourceCategory as String: kTISCategoryKeyboardInputSource as String,
                       kTISPropertyInputSourceIsSelectCapable as String: true] as [String: Any]
        let enabled = TISCreateInputSourceList(filters as CFDictionary, false)?.takeRetainedValue() as? [TISInputSource] ?? []
        // Limit direct selection to keyboard layouts, where there is no IME composition to commit.
        guard enabled.allSatisfy({ property($0, kTISPropertyInputSourceType) as? String == kTISTypeKeyboardLayout as String }) else {
            sources = []
            return
        }
        sources = enabled.compactMap { source in
            guard let id = property(source, kTISPropertyInputSourceID) as? String else { return nil }
            let language = (property(source, kTISPropertyInputSourceLanguages) as? [String])?.first
            let name = property(source, kTISPropertyLocalizedName) as? String ?? "?"
            let code = language?.split(separator: "-").first.map(String.init) ?? name
            let layout = KeyboardLayout(id: id, abbreviation: String(code.prefix(3)).uppercased())
            return (layout, source)
        }
        // In the user's two-layout case, the labels are EN and RU. Disambiguate layouts sharing a language.
        let counts = Dictionary(grouping: sources, by: { $0.layout.abbreviation }).mapValues(\.count)
        for index in sources.indices where counts[sources[index].layout.abbreviation, default: 0] > 1 {
            let name = property(sources[index].source, kTISPropertyLocalizedName) as? String ?? "?"
            sources[index].layout = KeyboardLayout(id: sources[index].layout.id, abbreviation: String(name.prefix(3)).uppercased())
        }
    }

    private func currentID() -> String? {
        guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue() else { return nil }
        return property(source, kTISPropertyInputSourceID) as? String
    }

    private func switchLayout(releasedAt: TimeInterval) {
        guard monitor != nil, isActive, keyboardUptime() - releasedAt < 0.2 else {
            trace("language", "Fn tap skipped: inactive or stale")
            return
        }
        guard Self.nativeActionDisabled() else {
            disconnect()
            setStatus("Штатное действие Fn включено. Быстрая смена приостановлена.")
            return
        }
        guard !IsSecureEventInputEnabled(), DesktopSession.desktopAvailable(),
              keyboardUptime() - releasedAt < 0.2 else {
            trace("language", "Fn tap skipped: secure input, unavailable session or stale")
            return
        }
        confirmSelection()
        guard pending == nil, let id = currentID(), let previous = sources.first(where: { $0.layout.id == id })?.layout,
              let selected = KeyboardLayout.next(after: id, in: sources.map(\.layout)),
              let source = sources.first(where: { $0.layout.id == selected.id })?.source,
              keyboardUptime() - releasedAt < 0.2 else {
            trace("language", "Fn tap skipped: previous selection pending, layout unavailable or stale")
            return
        }
        let began = keyboardUptime()
        let result = TISSelectInputSource(source)
        let returned = keyboardUptime()
        trace("language", String(format: "select status=%d dispatch_ms=%.2f call_ms=%.2f", result,
                                 (began - releasedAt) * 1000, (returned - began) * 1000))
        guard result == noErr else { return }
        pending = (KeyboardLayoutChange(previous: previous, selected: selected), releasedAt)
        confirmSelection()
        guard pending != nil else { return }
        confirmation = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.confirmSelection()
            if self.pending != nil {
                trace("language", "selected layout not confirmed after 250ms")
                self.pending = nil
            }
            self.confirmation = nil
        }
    }

    private func confirmSelection() {
        guard let pending, currentID() == pending.change.selected.id else { return }
        self.pending = nil
        confirmation?.cancel()
        confirmation = nil
        trace("language", String(format: "confirmed %@ elapsed_ms=%.2f", pending.change.selected.abbreviation,
                                 (keyboardUptime() - pending.releasedAt) * 1000))
        publish?(.keyboardLayout(pending.change))
    }

    @objc nonisolated private func selectedSourceChanged(_ notification: Notification) {
        DispatchQueue.main.async { [weak self] in self?.confirmSelection() }
    }

    @objc nonisolated private func availableSourcesChanged(_ notification: Notification) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.publish != nil else { return }
            self.reloadSources()
            if self.sources.count < 2 {
                self.disconnect()
                self.setStatus("Нужны две или больше обычных раскладок клавиатуры.")
            } else if self.monitor == nil {
                self.connect()
            }
        }
    }
}
