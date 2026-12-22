import AppKit
import Darwin

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let media = MediaControlsModule()
    private let keyboardLayout = KeyboardLayoutModule()
    private let playback = MusicPlayback()
    private var artworkData: Data?
    private var artwork: NSImage?
    private var artworkTint: NSColor?
    private var hoverTask: Task<Void, Never>?
    private var interaction = NotchInteraction()
    private var needsNotchReposition = false
    private var overPanel = false
    private let shelfReceiver = FileShelfReceiver()
    private var filePicker: NSOpenPanel?
    private var shelfVisibleUntil: TimeInterval = 0
    private let notifications = NotificationModule()
    private let defaults = UserDefaults.standard
    private let mediaPreference = "ReplaceSystemMediaHUD"
    private let keyboardLayoutPreference = "QuickFnLayout"
    private let downloadsPreference = "WatchDownloadsFolder"
    private let fileDropsPreference = "AcceptFileDrops"
    private var fileDropsItem: NSMenuItem?
    private var privateItem: NSMenuItem?
    private var clearShelfItem: NSMenuItem?
    private var accessItem: NSMenuItem?
    private let privatePreference = "HidePreviewDetails"
    private var fileFeedbackTask: Task<Void, Never>?
    private var needsFocus = false
    private var dropHandler: ((NSPasteboard) -> Bool)? {
        guard defaults.bool(forKey: fileDropsPreference) else { return nil }
        return { [weak self] in self?.shelfReceiver.accept($0) ?? false }
    }
    private var downloadWatcher: DownloadWatcher?
    private var downloadGeneration = 0
    private lazy var appearance = PanelAppearance(defaults: defaults)
    private var activity = NotchActivity()
    private var interactiveNotch: InteractiveNotch?
    private var panel: NotchPanel?
    private var expiry: Task<Void, Never>?
    private var expiryDeadline: TimeInterval?
    private var statusItem: NSStatusItem?
    private let displayAwake = DisplayAwake()
    private var awakeItem: NSMenuItem?
    private var mediaItem: NSMenuItem?
    private var keyboardLayoutItem: NSMenuItem?
    private var keyboardLayoutStatusItem: NSMenuItem?
    private var inputAccessItem: NSMenuItem?
    private var volumeNumberItem: NSMenuItem?
    private var brightnessNumberItem: NSMenuItem?
    private var durationMenu: NSMenu?
    private var indicatorStyleMenu: NSMenu?
    private var downloadsItem: NSMenuItem?
    private var swipeDiagnosticItem: NSMenuItem?
    private var swipeDiagnostic: Task<Void, Never>?
    private var diagnosticSpaceChanges = 0
    private var session = DesktopSession()
    private var runningServices = false
    private var closingReader = false
    private var resumeTask: Task<Void, Never>?
    private var heartbeat: Task<Void, Never>?
    private var terminating = false
    private var repliedToQuit = false
    private var mediaPaused = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        DiagnosticLog.shared.start()
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") ?? "?"
        trace("app", "start version=\(version) pid=\(ProcessInfo.processInfo.processIdentifier) \(ProcessInfo.processInfo.operatingSystemVersionString)")
        defaults.register(defaults: [mediaPreference: defaults.bool(forKey: "ShowReadOnlyMediaIndicators"),
                                     fileDropsPreference: true])
        // A timeout on the application element alone does not apply to its children.
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.08)
        activity.levelDuration = appearance.duration.seconds
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(activeSpaceDidChange(_:)),
            name: NSWorkspace.activeSpaceDidChangeNotification,
            object: NSWorkspace.shared
        )
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification,
                     NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification,
                     NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(
                self, selector: #selector(workspacePowerChanged(_:)), name: name, object: NSWorkspace.shared
            )
        }
        for name in [DesktopSession.locked, DesktopSession.unlocked] {
            DistributedNotificationCenter.default().addObserver(self, selector: #selector(workspacePowerChanged(_:)),
                name: name, object: nil, suspensionBehavior: .deliverImmediately)
        }
        setUpMenu()
        keyboardLayout.statusChanged = { [weak self] in self?.updateKeyboardLayoutMenu() }
        let notch = InteractiveNotch()
        notch.openInbox = { [weak self] in self?.openInbox() }
        activity.privatePreviews = defaults.bool(forKey: privatePreference)
        shelfReceiver.deliver = { [weak self] in self?.stageFiles($0, offered: $1) }
        shelfReceiver.available = { [weak self] in self?.activity.transfers.available ?? 0 }
        shelfReceiver.feedback = { [weak self] in self?.showFileFeedback($0) }
        notch.canAcceptFiles = { [weak self] in (self?.activity.transfers.available ?? 0) > 0 }
        notch.receiveDrop = dropHandler
        notch.dragHover = { [weak self] in self?.incomingDrag($0, target: .notch) }
        interactiveNotch = notch
        notch.hoverChanged = { [weak self] inside in
            self?.interaction.hover(inside, buttonDown: NSEvent.pressedMouseButtons & 1 != 0)
            self?.scheduleHover()
        }
        playback.changed = { [weak self] in self?.updatePlayback() }
        media.failed = { [weak self] message in
            guard let self else { return }
            NSLog("DisplayControl media HUD: %@", message)
            trace("app", "media replacement disabled: \(message)")
            self.defaults.set(false, forKey: self.mediaPreference)
            self.mediaItem?.toolTip = message
        }
        notifications.replacesSystemHUD = false
        resumeServices()
        if !runningServices { scheduleResume() }
    }

    private func resumeServices() {
        guard !terminating, !runningServices else { return }
        guard !closingReader, session.canResume, DesktopSession.desktopAvailable() else {
            trace("session", "resume deferred readerClosing=\(closingReader) sessionReady=\(session.canResume)")
            return
        }
        runningServices = true
        trace("session", "services resumed replacement=\(mediaEnabled)")
        startHeartbeat()
        interactiveNotch?.reposition()
        playback.start()
        start(notifications)
        if mediaEnabled {
            start(media)
        }
        if defaults.bool(forKey: keyboardLayoutPreference) { start(keyboardLayout) }
        if defaults.bool(forKey: downloadsPreference) { startDownloads() }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !terminating else { return .terminateLater }
        terminating = true
        shelfReceiver.reset()
        filePicker?.cancel(nil)
        trace("app", "terminate requested")
        displayAwake.setEnabled(false)
        resumeTask?.cancel()
        runningServices = false
        heartbeat?.cancel()
        media.stop()
        keyboardLayout.stop()
        playback.stop()
        stopDownloads()
        scheduleExpiry(at: nil)
        hoverTask?.cancel()
        swipeDiagnostic?.cancel()
        interactiveNotch?.close()
        panel?.close()
        let reply: @MainActor @Sendable () -> Void = { [weak self] in
            guard let self, !self.repliedToQuit else { return }
            self.repliedToQuit = true
            sender.reply(toApplicationShouldTerminate: true)
        }
        // Give the reader an opportunity to restore banners even if a system process is busy.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: reply)
        notifications.stop {
            trace("app", "services stopped before exit")
            DiagnosticLog.shared.flush {
                DispatchQueue.main.async { reply() }
            }
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        displayAwake.setEnabled(false)
        DistributedNotificationCenter.default().removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    func applicationDidChangeScreenParameters(_ notification: Notification) {
        trace("screen", "parameters changed count=\(NSScreen.screens.count)")
        guard runningServices else { return }
        media.screenChanged()
        notifications.updateScreenBounds()
        if interaction.receiving {
            needsNotchReposition = true
            return
        }
        interactiveNotch?.reposition()
        panel?.reposition()
    }

    @objc nonisolated private func workspacePowerChanged(_ notification: Notification) {
        let name = notification.name
        DispatchQueue.main.async { [weak self] in self?.sessionChanged(name) }
    }

    private func sessionChanged(_ name: Notification.Name) {
        guard !terminating else { return }
        session.receive(name)
        trace("session", "event=\(name.rawValue) ready=\(session.canResume) running=\(runningServices)")
        if !session.canResume && displayAwake.isEnabled { setDisplayAwake(false) }
        resumeTask?.cancel()
        if session.canResume {
            scheduleResume()
        } else if runningServices {
            runningServices = false
            filePicker?.cancel(nil)
            heartbeat?.cancel()
            heartbeat = nil
            trace("session", "services suspended")
            media.stop()
            keyboardLayout.stop()
            playback.stop()
            stopDownloads()
            closingReader = true
            notifications.stop { [weak self] in
                guard let self else { return }
                self.closingReader = false
                if self.session.canResume { self.scheduleResume() }
            }
            interactiveNotch?.close()
            interactiveNotch?.setPanelVisible(false)
            panel?.close()
            panel = nil
            interaction = NotchInteraction()
            overPanel = false
            needsNotchReposition = false
            shelfVisibleUntil = 0
            hoverTask?.cancel()
            swipeDiagnostic?.cancel()
            swipeDiagnostic = nil
            swipeDiagnosticItem?.title = "Записать диагностику свайпа"
            scheduleExpiry(at: nil)
            needsFocus = false
            activity.endFileDrag()
            activity.dismiss()
        }
    }

    private func startHeartbeat() {
        heartbeat?.cancel()
        heartbeat = Task { [weak self] in
            while !Task.isCancelled {
                let started = ProcessInfo.processInfo.systemUptime
                do { try await Task.sleep(for: .seconds(60), tolerance: .seconds(5)) } catch { return }
                guard let self, self.runningServices else { return }
                var usage = rusage()
                let result = getrusage(RUSAGE_SELF, &usage)
                let elapsed = ProcessInfo.processInfo.systemUptime - started
                if result == 0 {
                    let cpu = Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec)
                        + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000_000
                    trace("health", "main heartbeat interval=\(Int(elapsed * 1000))ms cpu_total=\(cpu)s peak_rss=\(usage.ru_maxrss) bytes mediaActive=\(self.media.isActive)")
                } else {
                    trace("health", "main heartbeat interval=\(Int(elapsed * 1000))ms")
                }
            }
        }
    }

    private func scheduleResume() {
        resumeTask?.cancel()
        guard !terminating, !runningServices, session.canResume else { return }
        resumeTask = Task { [weak self] in
            // The unlock notification can precede the usable console session.
            for delay in [1, 2, 4] {
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                guard let self, !Task.isCancelled, !terminating, session.canResume, !runningServices else { return }
                resumeServices()
                if runningServices { return }
            }
        }
    }

    @objc nonisolated private func activeSpaceDidChange(_ notification: Notification) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            if self.swipeDiagnostic != nil {
                self.diagnosticSpaceChanges += 1
            }
            guard self.runningServices else { return }
            trace("screen", "active Space changed")
            if self.interaction.receiving {
                self.needsNotchReposition = true
                return
            }
            self.panel?.activeSpaceChanged()
            self.interactiveNotch?.activeSpaceChanged()
            guard self.expiry != nil else { return }
            let deadline = ProcessInfo.processInfo.systemUptime + 0.65
            if self.activity.keepVisible(until: deadline) {
                self.scheduleExpiry(at: deadline)
            }
        }
    }

    private var mediaEnabled: Bool {
        !mediaPaused && defaults.bool(forKey: mediaPreference)
    }

    private func start(_ module: any NotchModule) {
        module.start { [weak self] event in
            self?.receive(event)
        }
    }

    private func receive(_ event: NotchEvent) {
        switch event {
        case .level(let level): trace("app", "received level \(level.diagnosticSummary)")
        case .keyboardLayout: trace("app", "received keyboard layout")
        case .volumeOutput(let output): trace("app", "audio output changed \(output)")
        case .notification: trace("app", "notification received")
        }
        guard runningServices else {
            trace("app", "event dropped: desktop suspended")
            return
        }
        activity.receive(event, now: ProcessInfo.processInfo.systemUptime)
        refreshPanel()
    }

    private func updatePlayback() {
        let data = playback.track?.cover
        if data != artworkData {
            artworkData = data
            artwork = data.flatMap(NSImage.init(data:))
            artworkTint = .coverTint(data)
        }
        if !interaction.receiving { panel?.updateControls() }
    }

    private func incomingDrag(_ inside: Bool, target: NotchInteraction.Target) {
        hoverTask?.cancel()
        let wasReceiving = interaction.receiving
        interaction.drag(inside, target: target)
        guard runningServices else { return }
        if interaction.receiving {
            if !wasReceiving { panel?.pauseForFileDrag() }
            return
        }
        // Never order, resize or replace a destination from an AppKit drag callback.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.runningServices, !self.interaction.receiving else { return }
            if self.needsNotchReposition { self.interactiveNotch?.reposition() }
            self.panel?.resumeAfterIncomingDrag(screenChanged: self.needsNotchReposition)
            self.needsNotchReposition = false
            self.interactiveNotch?.refreshHoverLocation()
            self.overPanel = self.panel?.containsPointer == true
            self.refreshPanel()
            self.scheduleHover()
        }
    }

    private func scheduleHover() {
        hoverTask?.cancel()
        guard runningServices, !activity.isDraggingFiles, !interaction.receiving else { return }
        if interaction.canOpenHover && !activity.hasOpenPanel {
            hoverTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(520))
                guard !Task.isCancelled, let self, interaction.canOpenHover,
                      NSEvent.pressedMouseButtons & 1 == 0, !activity.hasOpenPanel else { return }
                activity.beginHover(playing: playback.track?.playing == true)
                if activity.transfers.files.isEmpty { playback.refresh() }
                refreshPanel()
            }
        } else if activity.isHoverOpen && !interaction.overNotch && !overPanel {
            let delay = max(0.35, shelfVisibleUntil - ProcessInfo.processInfo.systemUptime)
            hoverTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled, let self, activity.isHoverOpen, !interaction.overNotch, !overPanel,
                      panel?.isScrubbing != true, panel?.isHandlingInboxGesture != true,
                      !activity.isDraggingFiles else { return }
                activity.endHover()
                refreshPanel()
            }
        }
    }

    @objc private func openControls() {
        trace("ui", "open music")
        hoverTask?.cancel()
        needsFocus = true
        activity.openControls()
        playback.refresh()
        refreshPanel()
    }

    private func configure(_ view: NotchControls) {
        view.command = { [weak self] in self?.playback.perform($0) }
        view.seek = { [weak self] in self?.playback.seek(to: $0, track: $1) ?? false }
        view.syncPosition = { [weak self] in self?.playback.refresh() }
        view.scrubbingEnded = { [weak self] in self?.finishInput() }
        view.update(track: playback.track, message: playback.message, image: artwork, tint: artworkTint)
    }

    private func finishInput() {
        DispatchQueue.main.async { [weak self] in
            self?.refreshPanel()
            self?.scheduleHover()
        }
    }

    private func refreshPanel() {
        guard runningServices, !activity.isDraggingFiles, !interaction.receiving,
              panel?.isScrubbing != true, panel?.isHandlingInboxGesture != true else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if panel?.holdsLevel == true { activity.holdLevel(until: now + 0.65) }
        let (presentation, expires) = activity.presentation(now: now)
        if let presentation {
            if panel == nil {
                let panel = NotchPanel()
                panel.appearanceOptions = appearance
                panel.visibilityFailed = { [weak self] presentation in
                    guard let self, self.runningServices else { return }
                    self.notifications.restoreHiddenBanners()
                    guard presentation.isMediaHUD, self.mediaEnabled else { return }
                    trace("app", "media replacement paused after HUD visibility failure")
                    self.media.stop()
                    self.mediaPaused = true
                    self.mediaItem?.toolTip = "Плашка не была видна. Можно снова включить замену из меню."
                }
                panel.openInbox = { [weak self] in self?.openInbox() }
                panel.visibilityChanged = { [weak self] in self?.interactiveNotch?.setPanelVisible($0) }
                panel.topBandChanged = { [weak self] in self?.interactiveNotch?.setExpandedBand($0) }
                panel.beginAdjustment = { [weak self] control in
                    guard let self, runningServices, !interaction.receiving else { return nil }
                    return media.adjustment(for: control)
                }
                panel.controlsChanged = { [weak self] view in self?.configure(view) }
                panel.removeNotice = { [weak self] id in trace("ui", "dismiss notification"); self?.activity.removeNotice(id); self?.refreshPanel() }
                panel.clearNotices = { [weak self] in
                    trace("ui", "clear notifications")
                    self?.activity.clearNotices()
                    self?.refreshPanel()
                }
                panel.enableDownloads = { [weak self] in self?.startDownloads() }
                panel.canAcceptFiles = { [weak self] in (self?.activity.transfers.available ?? 0) > 0 }
                panel.receiveDrop = dropHandler
                panel.dragHover = { [weak self] in self?.incomingDrag($0, target: .panel) }
                panel.fileDragChanged = { [weak self, weak panel] dragging in
                    guard let self, self.runningServices, self.panel === panel else { return }
                    self.hoverTask?.cancel()
                    if dragging {
                        self.activity.beginFileDrag()
                    } else {
                        self.activity.endFileDrag()
                        self.interactiveNotch?.refreshHoverLocation()
                        self.overPanel = panel?.containsPointer == true
                        self.refreshPanel()
                        self.scheduleHover()
                    }
                }
                panel.openTransfers = { [weak self] in self?.openTransfers() }
                panel.requestAccess = { [weak self] in self?.requestAccess() }
                panel.addFiles = { [weak self] in self?.chooseFiles() }
                panel.fileError = { [weak self] in self?.showFileFeedback($0) }
                panel.removeFiles = { [weak self] selected in
                    self?.activity.removeFiles(selected)
                    self?.refreshPanel()
                }
                panel.hoverChanged = { [weak self] inside in
                    self?.overPanel = inside
                    if self?.activity.isHoverOpen == true { self?.scheduleHover() }
                }
                panel.inboxGestureEnded = { [weak self] in self?.finishInput() }
                panel.dismiss = { [weak self] in self?.hidePanel() }
                self.panel = panel
            }
            if needsFocus && activity.wantsKeyboard { panel?.requestKeyboardFocus() }
            needsFocus = false
            panel?.show(presentation, keyboard: activity.wantsKeyboard)
        } else {
            panel?.hide()
        }
        scheduleExpiry(at: expires)
    }

    private func scheduleExpiry(at deadline: TimeInterval?) {
        guard deadline != expiryDeadline else { return }
        expiry?.cancel()
        expiry = nil
        expiryDeadline = deadline
        guard let deadline else { return }
        expiry = Task { [weak self] in
            let remaining = max(0, deadline - ProcessInfo.processInfo.systemUptime)
            do {
                try await Task.sleep(for: .seconds(remaining))
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            expiry = nil
            expiryDeadline = nil
            refreshPanel()
        }
    }

    private func setUpMenu() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let icon = NSImage(systemSymbolName: "macbook", accessibilityDescription: "DisplayControl")
        icon?.isTemplate = true
        item.button?.image = icon
        item.button?.toolTip = Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "DisplayControl"

        let menu = NSMenu()
        menu.delegate = self
        awakeItem = addItem("Не гасить экран", action: #selector(toggleDisplayAwake), to: menu)
        awakeItem?.toolTip = "До отключения, блокировки экрана, сна или выхода из DisplayControl"
        menu.addItem(.separator())
        let adjustments = NSMenu(title: "Громкость и яркость")
        addItem("Громкость", action: #selector(showVolume), to: adjustments)
        addItem("Яркость", action: #selector(showBrightness), to: adjustments)
        menu.addItem(submenuItem("Громкость и яркость", menu: adjustments))
        addItem("Файлы и загрузки", action: #selector(openTransfers), to: menu)
        addItem("Добавить файлы…", action: #selector(chooseFiles), to: menu)
        clearShelfItem = addItem("Очистить полку", action: #selector(clearShelf), to: menu)
        clearShelfItem?.toolTip = "Убрать все ссылки с полки. Оригиналы останутся на диске."
        addItem("Музыка", action: #selector(openControls), to: menu)
        addItem("Уведомления", action: #selector(openInbox), to: menu)
        accessItem = addItem("Доступ к уведомлениям и медиаклавишам…", action: #selector(requestAccess), to: menu)
        addItem("Скрыть панель", action: #selector(hidePanel), to: menu)
        menu.addItem(.separator())

        let settings = NSMenu(title: "Настройки")
        settings.autoenablesItems = false
        settings.addItem(submenuItem("Внешний вид", menu: makeAppearanceMenu()))
        privateItem = addItem("Скрывать текст и имена файлов", action: #selector(togglePrivacy), to: settings)
        privateItem?.toolTip = "При наведении и в баннерах показывать только счётчики. Клик раскрывает список."
        fileDropsItem = addItem("Принимать файлы перетаскиванием", action: #selector(toggleFileDrops), to: settings)
        downloadsItem = addItem("Отслеживать загрузки", action: #selector(toggleDownloads), to: settings)
        settings.addItem(.separator())
        mediaItem = addItem("Заменять плашку громкости и яркости", action: #selector(toggleMedia), to: settings)
        let languageMenu = NSMenu(title: "Смена языка (Fn)")
        keyboardLayoutItem = addItem("Быстрая смена языка", action: #selector(toggleKeyboardLayout), to: languageMenu)
        let languageStatus = NSMenuItem(title: keyboardLayout.status, action: nil, keyEquivalent: "")
        languageMenu.addItem(languageStatus)
        keyboardLayoutStatusItem = languageStatus
        languageMenu.addItem(.separator())
        addItem("Настройки клавиатуры…", action: #selector(openKeyboardSettings), to: languageMenu)
        addItem("Мониторинг ввода…", action: #selector(openInputMonitoring), to: languageMenu)
        settings.addItem(submenuItem("Смена языка (Fn)", menu: languageMenu))
        updateKeyboardLayoutMenu()
        inputAccessItem = addItem("Открыть «Мониторинг ввода»…", action: #selector(openInputMonitoring), to: settings)
        inputAccessItem?.isHidden = true
        if #available(macOS 27.3, *) {
            addItem("System & App Protection Override…", action: #selector(requestAccess), to: settings)
        } else {
            addItem("«Универсальный доступ»…", action: #selector(requestAccess), to: settings)
        }
        menu.addItem(submenuItem("Настройки", menu: settings))

        let diagnostics = NSMenu(title: "Диагностика")
        addItem("Показать тестовое уведомление", action: #selector(showPreview), to: diagnostics)
        addItem("Открыть папку логов…", action: #selector(openLogs), to: diagnostics)
        swipeDiagnosticItem = addItem("Записать диагностику свайпа", action: #selector(recordSwipeDiagnostic), to: diagnostics)
        menu.addItem(submenuItem("Диагностика", menu: diagnostics))
        menu.addItem(.separator())
        addItem("Выйти из DisplayControl", action: #selector(quit), to: menu)
        item.menu = menu
        statusItem = item
    }

    @objc private func toggleDisplayAwake() {
        if displayAwake.isEnabled {
            setDisplayAwake(false)
        } else if !terminating, session.canResume, DesktopSession.desktopAvailable() {
            setDisplayAwake(true)
        } else {
            NSSound.beep()
        }
    }

    private func setDisplayAwake(_ enabled: Bool) {
        let success = displayAwake.setEnabled(enabled)
        let active = displayAwake.isEnabled
        awakeItem?.state = active ? .on : .off
        awakeItem?.title = success ? "Не гасить экран" :
            (active ? "Не удалось отключить режим. Повторить" : "Не удалось удержать экран. Повторить")
        let label = active ? "DisplayControl — экран не гаснет" : "DisplayControl"
        let icon = NSImage(systemSymbolName: active ? "cup.and.saucer.fill" : "macbook", accessibilityDescription: label)
        icon?.isTemplate = true
        statusItem?.button?.image = icon
        statusItem?.button?.toolTip = success ? label : awakeItem?.title
        if !success && session.canResume { NSSound.beep() }
    }

    private func makeAppearanceMenu() -> NSMenu {
        let menu = NSMenu(title: "Внешний вид")
        volumeNumberItem = addItem("Число громкости", action: #selector(toggleVolumeNumber), to: menu)
        brightnessNumberItem = addItem("Число яркости", action: #selector(toggleBrightnessNumber), to: menu)
        menu.addItem(.separator())

        let durations = NSMenu(title: "Время показа индикатора")
        for duration in IndicatorDuration.allCases {
            addItem(duration.title, action: #selector(selectDuration(_:)), to: durations).representedObject = duration.rawValue
        }
        menu.addItem(submenuItem("Время показа индикатора", menu: durations))
        durationMenu = durations
        let styles = NSMenu(title: "Форма индикатора")
        for style in IndicatorStyle.allCases {
            addItem(style.title, action: #selector(selectIndicatorStyle(_:)), to: styles).representedObject = style.rawValue
        }
        menu.addItem(submenuItem("Форма индикатора", menu: styles))
        indicatorStyleMenu = styles
        return menu
    }

    private func submenuItem(_ title: String, menu: NSMenu) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.submenu = menu
        return item
    }

    @discardableResult
    private func addItem(_ title: String, action: Selector, to menu: NSMenu) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        menu.addItem(item)
        return item
    }

    func menuWillOpen(_ menu: NSMenu) {
        trace("ui", "menu opened")
        if !runningServices { resumeServices() }
        guard runningServices else { return }
        notifications.connect()
        if mediaEnabled {
            media.connect()
        }
        if defaults.bool(forKey: keyboardLayoutPreference) { keyboardLayout.connect() }
        updateKeyboardLayoutMenu()
        mediaItem?.state = mediaEnabled ? (media.isActive ? .on : .mixed) : .off
        let mediaNeedsAccess = mediaEnabled && !media.isActive && !AXIsProcessTrusted()
        mediaItem?.title = mediaNeedsAccess
            ? "Заменять плашку громкости и яркости (нужен доступ)"
            : "Заменять плашку громкости и яркости"
        inputAccessItem?.isHidden = media.isActive || CGPreflightListenEventAccess() || (!mediaEnabled && mediaItem?.toolTip == nil)
        volumeNumberItem?.state = appearance.showVolumeNumber ? .on : .off
        brightnessNumberItem?.state = appearance.showBrightnessNumber ? .on : .off
        downloadsItem?.state = downloadWatcher == nil ? .off : .on
        privateItem?.state = activity.privatePreviews ? .on : .off
        clearShelfItem?.isHidden = activity.transfers.files.isEmpty
        accessItem?.isHidden = AXIsProcessTrusted()
        fileDropsItem?.state = defaults.bool(forKey: fileDropsPreference) ? .on : .off
        for item in durationMenu?.items ?? [] {
            item.state = (item.representedObject as? String) == appearance.duration.rawValue ? .on : .off
        }
        for item in indicatorStyleMenu?.items ?? [] {
            item.state = (item.representedObject as? String) == appearance.indicatorStyle.rawValue ? .on : .off
        }
    }

    private func saveAppearance() {
        trace("ui", "appearance volumeNumber=\(appearance.showVolumeNumber) brightnessNumber=\(appearance.showBrightnessNumber) duration=\(appearance.duration.rawValue) style=\(appearance.indicatorStyle.rawValue)")
        appearance.save(to: defaults)
        activity.levelDuration = appearance.duration.seconds
        panel?.appearanceOptions = appearance
    }

    @objc private func toggleVolumeNumber() {
        appearance.showVolumeNumber.toggle()
        saveAppearance()
    }

    @objc private func toggleBrightnessNumber() {
        appearance.showBrightnessNumber.toggle()
        saveAppearance()
    }

    @objc private func selectDuration(_ item: NSMenuItem) {
        guard let value = item.representedObject as? String, let duration = IndicatorDuration(rawValue: value) else { return }
        appearance.duration = duration
        saveAppearance()
    }

    @objc private func showVolume() { showLevel(.volume) }
    @objc private func showBrightness() { showLevel(.brightness) }

    private func showLevel(_ control: LevelControl) {
        guard runningServices else { return }
        media.show(control) { [weak self] event in self?.receive(event) }
    }

    @objc private func toggleMedia() {
        let enabled = !mediaEnabled
        mediaPaused = false
        trace("ui", "toggle replacement enabled=\(enabled)")
        mediaItem?.toolTip = nil
        defaults.set(enabled, forKey: mediaPreference)
        if enabled && runningServices {
            start(media)
            if !AXIsProcessTrusted() { requestAccess() }
        } else {
            media.stop()
        }
    }

    private func updateKeyboardLayoutMenu() {
        let enabled = defaults.bool(forKey: keyboardLayoutPreference)
        keyboardLayoutItem?.state = enabled ? (keyboardLayout.isActive ? .on : .mixed) : .off
        keyboardLayoutStatusItem?.title = keyboardLayout.status
        keyboardLayoutStatusItem?.isHidden = !enabled
    }

    @objc private func toggleKeyboardLayout() {
        let enabled = !defaults.bool(forKey: keyboardLayoutPreference)
        defaults.set(enabled, forKey: keyboardLayoutPreference)
        trace("ui", "quick Fn layout enabled=\(enabled)")
        if enabled && runningServices {
            start(keyboardLayout)
            if !CGPreflightListenEventAccess() { CGRequestListenEventAccess() }
        } else {
            keyboardLayout.stop()
        }
        updateKeyboardLayoutMenu()
    }

    @objc private func openKeyboardSettings() {
        trace("ui", "open keyboard settings")
        if let page = URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension") {
            NSWorkspace.shared.open(page)
        }
    }

    @objc private func selectIndicatorStyle(_ item: NSMenuItem) {
        guard let value = item.representedObject as? String, let style = IndicatorStyle(rawValue: value) else { return }
        appearance.indicatorStyle = style
        saveAppearance()
    }

    @objc private func openTransfers() {
        trace("ui", "open transfers")
        hoverTask?.cancel()
        needsFocus = true
        activity.openTransfers()
        refreshPanel()
    }

    @objc private func chooseFiles() {
        guard runningServices else { return }
        if let filePicker { filePicker.makeKeyAndOrderFront(nil); return }
        let picker = NSOpenPanel()
        picker.canChooseDirectories = true
        picker.canChooseFiles = true
        picker.allowsMultipleSelection = true
        picker.prompt = "Добавить в чёлку"
        filePicker = picker
        NSApp.activate()
        picker.begin { [weak self, weak picker] result in
            guard let self, let picker else { return }
            self.filePicker = nil
            guard result == .OK, self.runningServices else { return }
            self.needsFocus = true
            self.activity.openTransfers()
            self.stageFiles(picker.urls)
        }
    }

    @objc private func togglePrivacy() {
        activity.privatePreviews.toggle()
        defaults.set(activity.privatePreviews, forKey: privatePreference)
        refreshPanel()
    }

    @objc private func clearShelf() {
        guard !activity.isDraggingFiles else { return }
        shelfReceiver.reset()
        fileFeedbackTask?.cancel()
        shelfVisibleUntil = 0
        activity.clearFiles()
        panel?.forgetShelfSelection()
        trace("ui", "clear staged files")
        refreshPanel()
    }

    private func showFileFeedback(_ message: String) {
        guard runningServices else { return }
        activity.fileFeedback(message)
        presentShelf()
    }

    private func stageFiles(_ urls: [URL], offered: Int? = nil) {
        guard !terminating, !urls.isEmpty else { return }
        hoverTask?.cancel()
        activity.stageFiles(urls, offered: offered)
        trace("files", "staged count=\(urls.count) total=\(activity.transfers.files.count)")
        guard runningServices else { return }
        presentShelf()
    }

    private func presentShelf() {
        fileFeedbackTask?.cancel()
        if activity.transfers.feedback != nil {
            fileFeedbackTask = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(4)) } catch { return }
                self?.activity.fileFeedback(nil)
                self?.refreshPanel()
            }
        }
        shelfVisibleUntil = ProcessInfo.processInfo.systemUptime + (activity.transfers.feedback == nil ? 1.5 : 4)
        activity.showStagedFiles()
        interactiveNotch?.refreshHoverLocation()
        refreshPanel()
        overPanel = panel?.containsPointer == true
        scheduleHover()
    }

    @objc private func toggleFileDrops() {
        let enabled = !defaults.bool(forKey: fileDropsPreference)
        defaults.set(enabled, forKey: fileDropsPreference)
        interactiveNotch?.receiveDrop = dropHandler
        panel?.receiveDrop = dropHandler
        trace("files", "drop destinations enabled=\(enabled)")
    }

    @objc private func toggleDownloads() {
        trace("ui", "toggle downloads")
        if downloadWatcher == nil {
            openTransfers()
            startDownloads()
        } else {
            stopDownloads()
            defaults.set(false, forKey: downloadsPreference)
            refreshPanel()
        }
    }

    private func startDownloads() {
        guard runningServices, downloadWatcher == nil else { return }
        downloadGeneration &+= 1
        let generation = downloadGeneration
        trace("downloads", "start watcher")
        let watcher = DownloadWatcher { [weak self] downloads in
            DispatchQueue.main.async {
                guard let self, self.downloadGeneration == generation else { return }
                trace("downloads", "update count=\(downloads?.count ?? 0) success=\(downloads != nil)")
                if downloads == nil {
                    self.stopDownloads()
                    self.defaults.set(false, forKey: self.downloadsPreference)
                }
                self.activity.setDownloads(downloads, now: ProcessInfo.processInfo.systemUptime)
                self.refreshPanel()
            }
        }
        downloadWatcher = watcher
        defaults.set(true, forKey: downloadsPreference)
        activity.setMonitoring(.watching)
        watcher.start()
        refreshPanel()
    }

    private func stopDownloads() {
        downloadGeneration &+= 1
        if downloadWatcher != nil { trace("downloads", "stop watcher") }
        downloadWatcher?.stop()
        downloadWatcher = nil
        activity.setMonitoring(.off)
    }

    @objc private func requestAccess() {
        trace("ui", "open accessibility settings")
        if #unavailable(macOS 27.3), !AXIsProcessTrusted() {
            AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        }
        openPrivacySettings("Privacy_Accessibility")
    }

    @objc private func openInputMonitoring() {
        trace("ui", "open input monitoring")
        openPrivacySettings("Privacy_ListenEvent")
    }

    private func openPrivacySettings(_ section: String) {
        if let page = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(section)") {
            NSWorkspace.shared.open(page)
        }
    }

    @objc private func openInbox() {
        guard !interaction.receiving else { return }
        trace("ui", "open inbox")
        hoverTask?.cancel()
        needsFocus = true
        activity.openInbox()
        refreshPanel()
    }

    @objc private func showPreview() {
        trace("ui", "test notification")
        notifications.showPreview()
    }

    @objc private func hidePanel() {
        trace("ui", "hide panel")
        hoverTask?.cancel()
        activity.dismiss()
        refreshPanel()
    }

    @objc private func openLogs() {
        trace("ui", "open log folder")
        NSWorkspace.shared.open(DiagnosticLog.directory)
    }

    @objc private func recordSwipeDiagnostic() {
        trace("swipe", "diagnostic requested")
        guard swipeDiagnostic == nil else { return }
        openInbox()
        guard let panel else { return }
        diagnosticSpaceChanges = 0
        swipeDiagnosticItem?.title = "Запись свайпа…"
        swipeDiagnostic = Task { [weak self] in
            let started = ProcessInfo.processInfo.systemUptime
            var report = "DisplayControl swipe diagnostic\nmacOS \(ProcessInfo.processInfo.operatingSystemVersionString)\n"
            var previous: String?
            var elapsed = 0.0
            while elapsed < 12 {
                guard let self, !Task.isCancelled else { return }
                let changes = self.diagnosticSpaceChanges
                let sample = await panel.diagnosticState()
                guard !Task.isCancelled else { return }
                let state = "spaceChanges=\(changes) \(sample)"
                if state != previous {
                    report += "\(String(format: "%.3f", elapsed)) \(state)\n"
                    trace("swipe", state)
                    previous = state
                }
                try? await Task.sleep(for: .milliseconds(120))
                elapsed = ProcessInfo.processInfo.systemUptime - started
            }
            guard let self, !Task.isCancelled else { return }
            report += "\(String(format: "%.3f", elapsed)) end\n"
            DiagnosticLog.shared.writeSwipeReport(report) { [weak self] success in
                DispatchQueue.main.async {
                    self?.swipeDiagnosticItem?.title = success ? "Записать диагностику свайпа ещё раз" : "Ошибка записи. Повторить диагностику…"
                }
            }
            trace("swipe", "diagnostic finished")
            self.swipeDiagnostic = nil
        }
    }

    @objc private func quit() {
        trace("ui", "quit")
        NSApp.terminate(nil)
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
