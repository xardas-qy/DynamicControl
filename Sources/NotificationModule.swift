import AppKit
import IOKit.ps

@MainActor
final class NotificationModule: NSObject, NotchModule {
    private var publish: ((NotchEvent) -> Void)?
    private var sources: [NativeBannerSource] = []
    private var service: ServiceRunLoop?
    private var stopping = false
    private var stopCallbacks: [@MainActor @Sendable () -> Void] = []
    private var generation = 0
    private var powerSource: CFRunLoopSource?
    private var lastBatteryWarning = kIOPSLowBatteryWarningNone
    private var lastBatteryBanner: TimeInterval?
    private var batteryFallback: Task<Void, Never>?
    var replacesSystemHUD = true {
        didSet { if oldValue != replacesSystemHUD { connect() } }
    }

    func start(publish: @escaping (NotchEvent) -> Void) {
        guard service == nil, !stopping else { return }
        self.publish = publish
        service = ServiceRunLoop(name: "DisplayControl banner reader")
        let version = generation
        sources = NativeBannerSource.Kind.allCases.map { kind in
            NativeBannerSource(kind: kind) { [weak self] event in
                DispatchQueue.main.async {
                    guard let self, self.generation == version, kind == .notifications || self.replacesSystemHUD else { return }
                    self.receive(event)
                }
            }
        }
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            workspace.addObserver(self, selector: #selector(workspaceDidChange(_:)), name: name, object: nil)
        }
        connect()
    }

    func connect() {
        guard service != nil else { return }
        let trusted = AXIsProcessTrusted()
        for source in sources {
            let enabled = trusted && (source.kind == .notifications || replacesSystemHUD)
            let pid = enabled ? NSRunningApplication.runningApplications(withBundleIdentifier: source.kind.bundleID)
                .first?.processIdentifier : nil
            service?.perform { source.connect(pid: pid) }
        }
        updateScreenBounds()
        if replacesSystemHUD && publish != nil {
            connectPowerSource()
        } else {
            disconnectPowerSource()
        }
    }

    func restoreHiddenBanners() {
        for source in sources { service?.perform { source.restoreAll() } }
    }

    func checkForSystemBanner() {
        guard replacesSystemHUD, let source = sources.first(where: { $0.kind == .systemBanners }) else { return }
        service?.perform { source.readSoon(retry: true, probe: true) }
    }

    func updateScreenBounds() {
        let frames = NSScreen.screens.map(\.frame)
        let bounds = frames.map(\.minX).min().flatMap { left in frames.map(\.maxX).max().map { left...$0 } }
        for source in sources { service?.perform { source.screenBounds = bounds } }
    }

    func stop() { stop(completion: {}) }

    func stop(completion: @escaping @MainActor @Sendable () -> Void) {
        if stopping {
            stopCallbacks.append(completion)
            return
        }
        generation += 1
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        disconnectPowerSource()
        let readers = sources
        sources = []
        publish = nil
        guard let service else { completion(); return }
        self.service = nil
        stopping = true
        stopCallbacks.append(completion)
        service.finish { [self] in
            for reader in readers { reader.disconnect() }
            DispatchQueue.main.async { [self] in
                stopping = false
                let callbacks = stopCallbacks
                stopCallbacks.removeAll()
                for callback in callbacks { callback() }
            }
        }
    }

    private func connectPowerSource() {
        guard powerSource == nil else { return }
        let context = Unmanaged.passUnretained(self).toOpaque()
        guard let source = IOPSNotificationCreateRunLoopSource({ context in
            guard let context else { return }
            MainActor.assumeIsolated {
                Unmanaged<NotificationModule>.fromOpaque(context).takeUnretainedValue().powerDidChange()
            }
        }, context)?.takeRetainedValue() else { return }
        powerSource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        powerDidChange()
    }

    private func disconnectPowerSource() {
        if let powerSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), powerSource, .commonModes)
            self.powerSource = nil
        }
        batteryFallback?.cancel()
        lastBatteryWarning = kIOPSLowBatteryWarningNone
    }

    private func powerDidChange() {
        let warning = IOPSGetBatteryWarningLevel()
        guard warning != lastBatteryWarning else { return }
        lastBatteryWarning = warning
        batteryFallback?.cancel()
        checkForSystemBanner()
        guard warning == kIOPSLowBatteryWarningEarly || warning == kIOPSLowBatteryWarningFinal else { return }
        batteryFallback = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(540))
            guard let self, !Task.isCancelled else { return }
            self.receive(.notification(SystemBannerText.lowBatteryNotice()))
        }
    }

    private func receive(_ event: NotchEvent) {
        if case .notification(let notice) = event, notice.symbol == SystemBannerText.lowBatterySymbol {
            let now = ProcessInfo.processInfo.systemUptime
            if let lastBatteryBanner, now - lastBatteryBanner < 4 { return }
            lastBatteryBanner = now
            batteryFallback?.cancel()
        }
        publish?(event)
    }

    @objc nonisolated private func workspaceDidChange(_ notification: Notification) {
        guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              let bundleID = app.bundleIdentifier,
              NativeBannerSource.Kind.allCases.contains(where: { $0.bundleID == bundleID }) else { return }
        Task { @MainActor [weak self] in self?.connect() }
    }

    func showPreview() {
        publish?(.notification(NotchNotification(
            source: "DisplayControl",
            symbol: "bell.fill",
            title: "Тестовое уведомление",
            body: "Нажми, чтобы открыть список.",
            sender: NotificationSender(bundleID: Bundle.main.bundleIdentifier, name: "DisplayControl")
        )))
    }
}

// All mutable state and AX callbacks are confined to the banner service run loop.
private final class NativeBannerSource: @unchecked Sendable {
    enum Kind: CaseIterable {
        case notifications, systemBanners

        var bundleID: String {
            switch self {
            case .notifications: "com.apple.notificationcenterui"
            case .systemBanners: "com.apple.controlcenter"
            }
        }
    }

    private struct Banner {
        let id: String
        let event: NotchEvent
    }

    private struct WindowContents {
        var isPanel = false
        var banners: [Banner] = []
        var canMove = false
        var dismissButton: AXUIElement?
    }

    private struct Placement {
        let original: CGPoint
        let hidden: CGPoint
    }

    private static let layoutChanged = "AXLayoutChanged"
    private static let notificationRoles: Set<String> = [
        "AXNotificationCenterBanner", "AXNotificationCenterAlert",
        "AXNotificationCenterBannerStack", "AXNotificationCenterAlertStack"
    ]

    let kind: Kind
    private let publish: @Sendable (NotchEvent) -> Void
    private var processID: pid_t?
    private var application: AXUIElement?
    private var observer: AXObserver?
    private var windows: Set<AXUIElement> = []
    private var placements: [AXUIElement: Placement] = [:]
    private var pendingRestores: [AXUIElement: Timer] = [:]
    var screenBounds: ClosedRange<CGFloat>?
    private var delivered: [String] = []
    private var visibleSystemBanners: Set<String> = []
    private var scanTimer: Timer?
    private var schedule = BannerScanSchedule()

    init(kind: Kind, publish: @escaping @Sendable (NotchEvent) -> Void) {
        self.kind = kind
        self.publish = publish
    }

    func connect(pid: pid_t?) {
        guard let pid else {
            if processID != nil { disconnect() }
            return
        }
        if processID == pid { return }
        disconnect()
        var observer: AXObserver?
        let callback: AXObserverCallback = { _, _, notification, context in
            guard let context else { return }
            let source = Unmanaged<NativeBannerSource>.fromOpaque(context).takeUnretainedValue()
            let created = notification as String == kAXWindowCreatedNotification
            source.readSoon(retry: created, probe: created && source.kind == .systemBanners)
        }
        let status = AXObserverCreate(pid, callback, &observer)
        guard status == .success, let observer else {
            trace("notifications", "observer failed kind=\(kind) status=\(status.rawValue)")
            return
        }
        trace("notifications", "observer connected kind=\(kind) pid=\(pid)")
        let application = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(application, 0.1)
        self.observer = observer
        self.application = application
        processID = pid
        var names = [kAXWindowCreatedNotification, kAXFocusedWindowChangedNotification, Self.layoutChanged]
        if kind == .notifications { names.append(kAXCreatedNotification) }
        observe(application, names: names)
        CFRunLoopAddSource(CFRunLoopGetCurrent(), AXObserverGetRunLoopSource(observer), .defaultMode)
        readSoon(retry: true)
    }

    func disconnect() {
        scanTimer?.invalidate()
        scanTimer = nil
        schedule = BannerScanSchedule()
        if let observer {
            CFRunLoopRemoveSource(CFRunLoopGetCurrent(), AXObserverGetRunLoopSource(observer), .defaultMode)
        }
        observer = nil
        application = nil
        processID = nil
        windows.removeAll()
        delivered.removeAll()
        visibleSystemBanners.removeAll()
        pendingRestores.values.forEach { $0.invalidate() }
        pendingRestores.removeAll()
        restoreAll()
    }

    func restoreAll() {
        for window in Array(placements.keys) {
            restore(window)
        }
    }

    private func observe(_ element: AXUIElement, names: [String]) {
        guard let observer else { return }
        let context = Unmanaged.passUnretained(self).toOpaque()
        for name in names {
            AXObserverAddNotification(observer, element, name as CFString, context)
        }
    }

    func readSoon(retry: Bool = false, probe: Bool = false) {
        guard application != nil else { return }
        schedule.request(retry: retry, probe: probe)
        armScan()
    }

    private func armScan() {
        guard scanTimer == nil, schedule.pending else { return }
        let delay = max(0, schedule.earliest - ProcessInfo.processInfo.systemUptime)
        let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            guard let self else { return }
            self.scanTimer = nil
            let start = ProcessInfo.processInfo.systemUptime
            let probe = self.schedule.begin()
            trace("notifications", "scan start kind=\(self.kind) probe=\(probe)")
            let succeeded = self.readWindows(probe: probe, deadline: start + 0.18)
            if !succeeded {
                for window in self.placements.keys { self.deferRestore(window) }
            }
            let finished = ProcessInfo.processInfo.systemUptime
            self.schedule.complete(now: finished, succeeded: succeeded)
            let retry = self.schedule.pending ? Int(((self.schedule.earliest - finished) * 1000).rounded()) : 0
            trace("notifications", "scan end kind=\(self.kind) success=\(succeeded) elapsed_ms=\(Int((finished - start) * 1000)) retry_ms=\(retry)")
            self.armScan()
        }
        timer.fireDate = Date(timeIntervalSinceNow: delay)
        scanTimer = timer
        RunLoop.current.add(timer, forMode: .default)
    }

    private func readWindows(probe: Bool, deadline: TimeInterval) -> Bool {
        guard let application else { return false }
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(application, kAXWindowsAttribute as CFString, &value)
        guard status == .success || status == .noValue else {
            trace("notifications", "AX windows failed status=\(status.rawValue)")
            return false
        }
        var available = value as? [AXUIElement] ?? []
        guard available.count <= 12 else { return false }
        if probe, kind == .systemBanners, let processID {
            for window in BannerAX.bannerWindows(in: application, pid: processID, deadline: deadline) where !available.contains(window) {
                available.append(window)
            }
        }
        // An offscreen toast can drop out of both window lists while its AX window still exists.
        // Keep tracking it so a rescan does not put it back and trigger another layout change.
        for (window, placement) in placements where !available.contains(window) {
            guard ProcessInfo.processInfo.systemUptime < deadline else { return false }
            if let position = BannerAX.position(window), abs(position.x - placement.hidden.x) < 1 {
                available.append(window)
            }
        }
        let active = Set(available)
        let names = [Self.layoutChanged, kAXUIElementDestroyedNotification]
        if let observer {
            for window in windows.subtracting(active) {
                for name in names { AXObserverRemoveNotification(observer, window, name as CFString) }
            }
        }
        for window in active.subtracting(windows) { observe(window, names: names) }
        windows = active
        var results: [(AXUIElement, WindowContents)] = []
        for window in available {
            guard ProcessInfo.processInfo.systemUptime < deadline else { return false }
            let contents: WindowContents?
            switch kind {
            case .notifications: contents = notificationContents(window, deadline: deadline)
            case .systemBanners: contents = systemBannerContents(window, deadline: deadline)
            }
            guard let contents else { return false }
            results.append((window, contents))
        }
        guard ProcessInfo.processInfo.systemUptime < deadline else { return false }
        if kind == .notifications, results.contains(where: { $0.1.isPanel }) {
            restoreAll()
            return true
        }

        for window in Array(placements.keys) where !active.contains(window) {
            restore(window)
        }
        defer {
            if delivered.count > 128 { delivered.removeFirst(delivered.count - 128) }
        }
        var currentSystemBanners: Set<String> = []
        for (window, contents) in results {
            guard ProcessInfo.processInfo.systemUptime < deadline else { return false }
            guard !contents.banners.isEmpty else {
                if placements[window] != nil { deferRestore(window) }
                continue
            }
            let alreadyMoved = placements[window] != nil
            let fresh: [Banner]
            switch kind {
            case .notifications:
                fresh = contents.banners.filter { !delivered.contains($0.id) }
            case .systemBanners:
                fresh = contents.banners.filter { !visibleSystemBanners.contains($0.id) }
                currentSystemBanners.formUnion(contents.banners.map(\.id))
            }
            // Keep windows with a reply/control in use or cards we couldn't read in their native position.
            if contents.canMove && (alreadyMoved || !fresh.isEmpty) {
                pendingRestores.removeValue(forKey: window)?.invalidate()
                if !alreadyMoved, !move(window), kind == .systemBanners, !fresh.isEmpty {
                    BannerAX.dismissSystemBanner(window, button: contents.dismissButton)
                }
            } else if alreadyMoved {
                restore(window)
            }
            for banner in fresh.reversed() {
                if kind == .notifications { delivered.append(banner.id) }
                publish(banner.event)
            }
        }

        visibleSystemBanners = currentSystemBanners
        return true
    }

    private func notificationContents(_ window: AXUIElement, deadline: TimeInterval) -> WindowContents? {
        guard let nodes = BannerAX.snapshot(window, limit: 144, deadline: deadline, includeStackingIdentifier: true,
                                            stopAt: { $0.id == "widget-editor-button" }) else { return nil }
        var contents = WindowContents()
        if nodes.contains(where: { $0.id == "widget-editor-button" }) {
            contents.isPanel = true
            return contents
        }
        var ancestors = [Int?]()
        var fields: [Int: [String: String]] = [:]
        var containers = Set<Int>()
        for (index, node) in nodes.enumerated() {
            let parent = node.parent.flatMap { ancestors[$0] }
            if Self.notificationRoles.contains(node.subrole) {
                if let parent { containers.insert(parent) }
                ancestors.append(index)
                fields[index] = [:]
            } else {
                ancestors.append(parent)
                let id = node.id.lowercased()
                guard let parent, let field = NotificationBannerText.field(for: id, isImage: node.role == kAXImageRole),
                      fields[parent]?[field] == nil else { continue }
                let text = field == "appicon" ? [node.detail, node.title, node.text].first { !$0.isEmpty } ?? "" : node.text
                if !text.isEmpty { fields[parent]?[field] = text }
            }
        }
        var readable = true
        for index in fields.keys.sorted() where !containers.contains(index) {
            let node = nodes[index]
            let stack = node.parent.flatMap { ancestors[$0] }.map { nodes[$0] }
            guard let notice = NotificationBannerText.parse(
                fields[index] ?? [:], cardIdentifier: node.id,
                stackingIdentifier: node.stackingIdentifier ?? stack?.stackingIdentifier,
                accessibilityDescription: node.detail
            ) else {
                readable = false
                continue
            }
            contents.banners.append(Banner(id: node.id.isEmpty ? String(CFHash(node.element)) : node.id,
                                           event: .notification(notice)))
        }
        contents.canMove = readable && ((BannerAX.attribute(window, kAXFocusedAttribute) as? Bool) != true)
        return contents
    }

    private func systemBannerContents(_ window: AXUIElement, deadline: TimeInterval) -> WindowContents? {
        guard let size = BannerAX.size(window), BannerAX.isCompactBannerSize(size) else { return WindowContents() }
        guard let nodes = BannerAX.snapshot(window, limit: 48, deadline: deadline) else { return nil }
        let identifiers = nodes.map(\.id)
        guard !identifiers.contains(where: {
            $0.hasPrefix("controlcenter-") || $0.hasPrefix("module-")
        }) else { return WindowContents() }
        let texts = nodes.flatMap { [$0.text, $0.detail] }.filter { !$0.isEmpty }
        guard let banner = SystemBannerText.parse(texts) else { return WindowContents() }
        let key = "\(CFHash(window)):\(banner.id)"
        let dismiss = nodes.first { $0.role == kAXButtonRole && SystemBannerText.dismissLabels.contains($0.text.lowercased()) }
        return WindowContents(banners: [Banner(id: key, event: banner.event)], canMove: true, dismissButton: dismiss?.element)
    }

    private func move(_ window: AXUIElement) -> Bool {
        guard let current = BannerAX.position(window), let size = BannerAX.size(window),
              current.x.isFinite, current.y.isFinite, size.width.isFinite, size.width > 0,
              let screenBounds else { return false }
        let left = screenBounds.lowerBound, right = screenBounds.upperBound
        guard current.x + size.width > left, current.x < right else { return true }
        let hidden = CGPoint(x: left - size.width - 80, y: current.y)
        guard placements.count < 12, BannerAX.setPosition(hidden, for: window) else { return false }
        placements[window] = Placement(original: current, hidden: hidden)
        trace("notifications", "native banner moved")
        return true
    }

    private func deferRestore(_ window: AXUIElement) {
        guard pendingRestores[window] == nil else { return }
        let timer = Timer(timeInterval: 0.7, target: RestoreAction { [weak self] in self?.restore(window) },
                          selector: #selector(RestoreAction.fire), userInfo: nil, repeats: false)
        timer.fireDate = Date(timeIntervalSinceNow: 0.7)
        pendingRestores[window] = timer
        RunLoop.current.add(timer, forMode: .default)
    }

    private func restore(_ window: AXUIElement) {
        pendingRestores.removeValue(forKey: window)?.invalidate()
        guard let placement = placements.removeValue(forKey: window),
              let current = BannerAX.position(window),
              abs(current.x - placement.hidden.x) < 1, abs(current.y - placement.hidden.y) < 1 else { return }
        let restored = BannerAX.setPosition(placement.original, for: window)
        trace("notifications", "native banner restore success=\(restored)")
    }
}

private final class RestoreAction: NSObject {
    private let action: () -> Void
    init(_ action: @escaping () -> Void) { self.action = action }
    @objc func fire() { action() }
}

/// Coalesces window changes and allows one delayed retry for a newly created banner.
struct BannerScanSchedule {
    private(set) var pending = false
    private(set) var earliest: TimeInterval = 0
    private var retry = false
    private var probe = false
    private var consecutiveFailures = 0

    mutating func request(retry: Bool, probe: Bool) {
        pending = true
        self.retry = self.retry || retry
        self.probe = self.probe || probe
    }

    mutating func begin() -> Bool {
        let useProbe = probe
        pending = retry
        probe = retry && probe
        retry = false
        return useProbe
    }

    mutating func complete(now: TimeInterval, succeeded: Bool) {
        consecutiveFailures = succeeded ? 0 : min(consecutiveFailures + 1, 4)
        // A newly created window often times out once while its AX tree loads.
        // Let one queued follow-up or new event through sooner. No polling.
        if consecutiveFailures == 1 {
            earliest = now + 0.35
        } else {
            earliest = now + (succeeded ? 0.22 : pow(2, Double(consecutiveFailures)))
        }
    }
}

enum NotificationBannerText {
    static func field(for id: String, isImage: Bool) -> String? {
        let key = id.lowercased().filter { $0.isLetter || $0.isNumber }
        switch key {
        case "title", "subtitle", "body", "header": return key
        case "appname", "applicationname", "appdisplayname", "applicationdisplayname", "sourceappname": return "appname"
        case "appidentifier", "applicationidentifier", "appid", "appbundleid", "appbundleidentifier",
             "bundleidentifier", "bundleid", "sectionidentifier", "sectionid", "sourceappidentifier": return "bundleid"
        case "appicon", "applicationicon", "sourceicon": return "appicon"
        case "icon" where isImage: return "appicon"
        default: return nil
        }
    }

    private static func bundleID(in value: String?) -> String? {
        guard let value else { return nil }
        let tokens = value.split { !($0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-")) }
        return tokens.first { token in
            let components = token.split(separator: ".", omittingEmptySubsequences: false)
            return token.count <= 200 && token.contains(where: \.isLetter) && components.count > 1
                && components.allSatisfy { $0.first.map { $0.isLetter || $0.isNumber } == true }
        }.map(String.init)
    }

    private static func cleanName(_ value: String?) -> String? {
        guard let name = value?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return nil }
        let placeholders = ["time sensitive", "срочное уведомление", "неотложное", "неотложное уведомление",
                            "notification", "уведомление", "app icon", "application icon", "иконка приложения"]
        return placeholders.contains(name.lowercased()) ? nil : name
    }

    private static func senderName(in description: String?, fields: [String: String]) -> String? {
        guard let description, !description.isEmpty else { return nil }
        func normalized(_ text: String) -> String {
            text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
        let text = normalized(description)
        let content = ["title", "subtitle", "body"].compactMap { fields[$0].map(normalized) }.filter { !$0.isEmpty }
        guard !content.isEmpty else { return nil }
        let header = fields["header"].map(normalized).flatMap { $0.isEmpty ? nil : $0 }
        let payloads = (header.map { [[$0] + content, content + [$0]] } ?? []) + [content]
        // The card description can include the app name before the visible text fields.
        // Use the entire payload to tell where the app name ends, even when the text contains commas.
        for labels in payloads {
            let payload = labels.joined(separator: ", ")
            for ending in ["", ", from iPhone", ", с iPhone", ", stacked", ", стопкой",
                           ", stacked, from iPhone", ", стопкой, с iPhone"] {
                let suffix = ", " + payload + ending
                if let range = text.range(of: suffix, options: [.anchored, .backwards, .caseInsensitive]),
                   let name = cleanName(String(text[..<range.lowerBound])),
                   header?.caseInsensitiveCompare(name) != .orderedSame {
                    return name
                }
            }
        }
        return nil
    }

    static func parse(_ fields: [String: String], cardIdentifier: String? = nil,
                      stackingIdentifier: String? = nil, accessibilityDescription: String? = nil) -> NotchNotification? {
        let title = fields["title"] ?? fields["subtitle"] ?? ""
        let body = [fields["title"] == nil ? nil : fields["subtitle"], fields["body"]]
            .compactMap { $0 }.joined(separator: " · ")
        guard !title.isEmpty || !body.isEmpty else { return nil }

        let header = fields["header"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let explicitName = cleanName(fields["appname"] ?? fields["applicationname"])
        let iconDescription = fields["appicon"]
        let iconBundleID = bundleID(in: iconDescription)
        let iconName = iconBundleID == iconDescription ? nil : cleanName(iconDescription)
        let reportedName = explicitName ?? senderName(in: accessibilityDescription, fields: fields) ?? iconName
        let name = reportedName ?? cleanName(header)
        let bundleID = bundleID(in: fields["bundleid"]) ?? bundleID(in: stackingIdentifier)
            ?? iconBundleID ?? bundleID(in: cardIdentifier)
        let source = reportedName
            ?? (header?.localizedCaseInsensitiveCompare("Time Sensitive") == .orderedSame ? "Срочное уведомление" : header)
            ?? ""
        let sender = bundleID == nil && name == nil ? nil : NotificationSender(bundleID: bundleID, name: name)
        return NotchNotification(
            source: source,
            symbol: "bell.fill",
            title: title.isEmpty ? body : title,
            body: title.isEmpty ? "" : body,
            sender: sender
        )
    }
}

enum SystemBannerText {
    static let lowBatterySymbol = "battery.25percent"

    static func lowBatteryNotice(body: String = "") -> NotchNotification {
        NotchNotification(source: "Аккумулятор", symbol: lowBatterySymbol, title: "Низкий заряд",
                          body: body.isEmpty ? "Подключи адаптер питания." : body)
    }

    static func parse(_ labels: [String]) -> (id: String, event: NotchEvent)? {
        var seen = Set<String>()
        let texts = labels.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !dismissLabels.contains($0.lowercased()) && seen.insert($0).inserted }
        let lowBatteryLabels = ["low battery", "low battery warning", "низкий уровень заряда", "низкий заряд"]
        if let title = texts.first(where: { lowBatteryLabels.contains($0.lowercased()) }) {
            let body = texts.first {
                let lower = $0.lowercased()
                return $0 != title && (lower.contains("plug in") || lower.contains("подзаряд") || lower.contains("%"))
            } ?? ""
            return ("battery:low", .notification(lowBatteryNotice(body: body)))
        }
        let statuses = ["charging", "зарядка", "low power mode enabled", "режим энергосбережения включен",
                        "listening mode", "режим прослушивания", "noise cancellation", "шумоподавление",
                        "conversation awareness", "распознавание разговора", "transparency", "прозрачность", "adaptive", "адаптивность"]
        guard let title = texts.first(where: { statuses.contains($0.lowercased()) }) else { return nil }
        let body = texts.first { $0 != title && !$0.hasPrefix("ControlCenterApp.") } ?? ""
        let charge = ["charging", "зарядка"].contains(title.lowercased())
        let notice = NotchNotification(source: "macOS", symbol: charge ? "battery.100percent.bolt" : "bell.fill",
                                       title: title, body: body)
        return ("\(title)\n\(body)", .notification(notice))
    }

    static let dismissLabels: Set<String> = ["dismiss", "close", "закрыть"]
}

private enum BannerAX {
    static func attribute(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
        var result: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, key as CFString, &result) == .success ? result : nil
    }

    struct Node {
        let element: AXUIElement
        let parent: Int?
        let id, role, subrole, title, detail, text: String
        let stackingIdentifier: String?
    }

    static func snapshot(_ root: AXUIElement, limit: Int, deadline: TimeInterval, includeStackingIdentifier: Bool = false,
                         stopAt: (Node) -> Bool = { _ in false }) -> [Node]? {
        var attributes = [kAXChildrenAttribute, kAXIdentifierAttribute, kAXRoleAttribute, kAXSubroleAttribute,
                          kAXValueAttribute, kAXTitleAttribute, kAXDescriptionAttribute]
        if includeStackingIdentifier { attributes.append("AXStackingIdentifier") }
        let keys = attributes as CFArray
        var pending: [(AXUIElement, Int?)] = [(root, nil)]
        var seen: Set<AXUIElement> = [root]
        var result: [Node] = []
        while result.count < pending.count {
            guard ProcessInfo.processInfo.systemUptime < deadline else { return nil }
            let index = result.count
            let (element, parent) = pending[index]
            var values: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(element, keys, [], &values) == .success,
                  let fields = values as? [Any], fields.count == attributes.count else { return nil }
            for field in fields.prefix(7) {
                let object = field as CFTypeRef
                guard CFGetTypeID(object) == AXValueGetTypeID() else { continue }
                let value = unsafeDowncast(object, to: AXValue.self)
                guard AXValueGetType(value) == .axError else { continue }
                var error = AXError.success
                if AXValueGetValue(value, .axError, &error),
                   [.cannotComplete, .invalidUIElement, .apiDisabled, .failure].contains(error) { return nil }
            }
            func string(_ i: Int) -> String {
                let text = (fields[i] as? String) ?? (fields[i] as? NSAttributedString)?.string ?? ""
                return String(text.prefix(1024)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            let title = string(5), detail = string(6), value = string(4)
            let stackingIdentifier = includeStackingIdentifier ? string(7) : ""
            let node = Node(element: element, parent: parent, id: string(1), role: string(2), subrole: string(3),
                            title: title, detail: detail, text: [value, title, detail].first { !$0.isEmpty } ?? "",
                            stackingIdentifier: stackingIdentifier.isEmpty ? nil : stackingIdentifier)
            result.append(node)
            if stopAt(node) { return result }
            if let children = fields[0] as? [AXUIElement] {
                guard children.count <= limit else { return nil }
                for child in children where seen.insert(child).inserted {
                    guard pending.count < limit else { return nil }
                    pending.append((child, index))
                }
            }
        }
        return result
    }

    static func isCompactBannerSize(_ size: CGSize) -> Bool {
        (64...800).contains(size.width) && (18...240).contains(size.height)
    }

    static func bannerWindows(in application: AXUIElement, pid: pid_t, deadline: TimeInterval) -> [AXUIElement] {
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                kCGNullWindowID) as? [[String: Any]] ?? []
        var result: [AXUIElement] = []
        for info in windows where (info[kCGWindowOwnerPID as String] as? Int32) == pid {
            guard ProcessInfo.processInfo.systemUptime < deadline, result.count < 6 else { break }
            guard let bounds = info[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary),
                  isCompactBannerSize(frame.size),
                  (info[kCGWindowAlpha as String] as? Double ?? 0) > 0 else { continue }
            var hit: AXUIElement?
            guard AXUIElementCopyElementAtPosition(application, Float(frame.midX), Float(frame.midY), &hit) == .success,
                  let hit else { continue }
            let window: AXUIElement
            if let value = attribute(hit, kAXWindowAttribute), CFGetTypeID(value) == AXUIElementGetTypeID() {
                window = unsafeDowncast(value, to: AXUIElement.self)
            } else if attribute(hit, kAXRoleAttribute) as? String == kAXWindowRole {
                window = hit
            } else { continue }
            guard let position = position(window), let size = size(window),
                  isCompactBannerSize(size), CGRect(origin: position, size: size).intersects(frame) else { continue }
            if !result.contains(window) { result.append(window) }
        }
        return result
    }

    static func dismissSystemBanner(_ window: AXUIElement, button: AXUIElement?) {
        if let button {
            let status = AXUIElementPerformAction(button, kAXPressAction as CFString)
            if status == .success || status == .cannotComplete { return }
        }
        _ = AXUIElementPerformAction(window, kAXCancelAction as CFString)
    }

    static func position(_ element: AXUIElement) -> CGPoint? {
        guard let value = attribute(element, kAXPositionAttribute), CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero
        return AXValueGetValue(unsafeDowncast(value, to: AXValue.self), .cgPoint, &point) ? point : nil
    }

    static func size(_ element: AXUIElement) -> CGSize? {
        guard let value = attribute(element, kAXSizeAttribute), CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var size = CGSize.zero
        return AXValueGetValue(unsafeDowncast(value, to: AXValue.self), .cgSize, &size) ? size : nil
    }

    static func setPosition(_ position: CGPoint, for element: AXUIElement) -> Bool {
        var position = position
        guard let value = AXValueCreate(.cgPoint, &position) else { return false }
        return AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, value) == .success
    }
}
