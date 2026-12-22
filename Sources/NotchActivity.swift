import Foundation

enum NotchPresentation: Equatable {
    case level(LevelIndicator)
    case keyboardLayout(KeyboardLayoutChange)
    case controls
    case summary(notices: Int, files: Int, downloads: Int, feedback: String? = nil)
    case notification(NotchNotification)
    case inbox([NotchNotification])
    case transfers(TransferState)
}

extension NotchPresentation {
    var isMediaHUD: Bool {
        if case .level = self { return true }
        return false
    }

    var diagnosticKind: String {
        switch self {
        case .level(let level): "level.\(level.control)"
        case .keyboardLayout: "keyboardLayout"
        case .controls: "controls"
        case .summary: "private summary"
        case .notification: "notification"
        case .inbox(let notices): "inbox count=\(notices.count)"
        case .transfers(let state): "transfers downloads=\(state.downloads.count) files=\(state.files.count)"
        }
    }
}

struct NotchActivity {
    var privatePreviews = false
    var wantsKeyboard: Bool { openPanel != nil && !isHoverOpen }
    var levelDuration = IndicatorDuration.standard.seconds
    private var level: (indicator: LevelIndicator, expires: TimeInterval)?
    private var keyboardLayout: (change: KeyboardLayoutChange, expires: TimeInterval)?
    private var banner: (notice: NotchNotification, expires: TimeInterval)?
    private var inbox: [NotchNotification] = [] {
        didSet { newestFirst = nil }
    }
    private var newestFirst: [NotchNotification]?
    private(set) var transfers = TransferState()
    private(set) var isDraggingFiles = false
    private var downloadNoticeUntil: TimeInterval?
    private enum OpenPanel {
        case inbox, controls, transfers, hoverInbox, hoverControls, hoverTransfers
    }
    private var openPanel: OpenPanel?

    private var inboxOpen: Bool { openPanel == .inbox || openPanel == .hoverInbox }
    var hasOpenPanel: Bool { openPanel != nil }
    var isHoverOpen: Bool { openPanel == .hoverInbox || openPanel == .hoverControls || openPanel == .hoverTransfers }

    mutating func receive(_ event: NotchEvent, now: TimeInterval) {
        switch event {
        case .level(let indicator):
            keyboardLayout = nil
            let duration = indicator.source == .menu ? max(3, levelDuration) : levelDuration
            level = (indicator, now + duration)
        case .keyboardLayout(let change):
            level = nil
            keyboardLayout = (change, now + levelDuration)
        case .volumeOutput(let output):
            if let level, level.expires > now, level.indicator.control == .volume {
                let current = level.indicator
                self.level = (output.indicator(level: current.value, muted: current.muted), level.expires)
            }
        case .notification(let notice):
            inbox.append(notice)
            if !inboxOpen {
                banner = (notice, now + 4)
            }
        }
    }

    mutating func removeNotice(_ id: UUID) {
        inbox.removeAll { $0.id == id }
        if banner?.notice.id == id { banner = nil }
    }

    mutating func clearNotices() {
        inbox.removeAll()
        banner = nil
    }

    mutating func openInbox() {
        dismiss()
        openPanel = .inbox
    }

    mutating func openControls() {
        dismiss()
        openPanel = .controls
    }

    mutating func openTransfers() {
        dismiss()
        openPanel = .transfers
    }

    mutating func setDownloads(_ downloads: [PartialDownload]?, now: TimeInterval) {
        let next = downloads ?? []
        let existing = Set(transfers.downloads.map(\.url))
        transfers.monitoring = downloads == nil ? .unavailable : .watching
        transfers.downloads = next
        if next.isEmpty {
            downloadNoticeUntil = nil
        } else if openPanel == nil && next.contains(where: { !existing.contains($0.url) }) {
            downloadNoticeUntil = now + 3
        }
    }

    mutating func setMonitoring(_ mode: TransferState.Monitoring) {
        transfers.monitoring = mode
        if mode == .off {
            transfers.downloads = []
            downloadNoticeUntil = nil
        }
    }

    mutating func stageFiles(_ urls: [URL], offered: Int? = nil) {
        var known = Set(transfers.files)
        let incoming = urls.filter(\.isFileURL).map(\.standardizedFileURL).filter { known.insert($0).inserted }
        let accepted = Array(incoming.prefix(transfers.available))
        transfers.files.insert(contentsOf: accepted, at: 0)
        let total = max(offered ?? 0, urls.count)
        if accepted.count == total {
            transfers.feedback = nil
        } else if accepted.isEmpty && incoming.isEmpty && !urls.isEmpty {
            transfers.feedback = "Уже на полке"
        } else if accepted.isEmpty && transfers.available == 0 {
            transfers.feedback = "Полка заполнена. Освободи место."
        } else {
            transfers.feedback = "Добавлено \(accepted.count) из \(total)"
        }
    }

    mutating func fileFeedback(_ message: String?) { transfers.feedback = message }

    mutating func removeFiles(_ urls: Set<URL>) {
        transfers.files.removeAll { urls.contains($0) }
        transfers.feedback = nil
    }

    mutating func clearFiles() {
        transfers.files = []
        transfers.feedback = nil
    }

    mutating func showStagedFiles() {
        guard !transfers.files.isEmpty || transfers.feedback != nil else { return }
        let pinned = openPanel == .transfers
        dismiss()
        openPanel = pinned ? .transfers : .hoverTransfers
    }

    mutating func beginFileDrag() { isDraggingFiles = !transfers.files.isEmpty }
    mutating func endFileDrag() { isDraggingFiles = false }

    mutating func beginHover(playing: Bool) {
        guard openPanel == nil else { return }
        if !transfers.files.isEmpty {
            openPanel = .hoverTransfers
            banner = nil
        } else if playing {
            openPanel = .hoverControls
        } else {
            openPanel = transfers.downloads.isEmpty && transfers.files.isEmpty ? .hoverInbox : .hoverTransfers
        }
        if !playing { banner = nil }
    }

    mutating func endHover() {
        if isHoverOpen && !isDraggingFiles {
            openPanel = nil
            newestFirst = nil
        }
    }

    mutating func dismiss() {
        openPanel = nil
        newestFirst = nil
        level = nil
        keyboardLayout = nil
        banner = nil
        downloadNoticeUntil = nil
    }

    mutating func holdLevel(until deadline: TimeInterval) {
        if let level, level.expires < deadline { self.level?.expires = deadline }
    }

    mutating func keepVisible(until deadline: TimeInterval) -> Bool {
        if let level {
            guard level.expires < deadline else { return false }
            self.level?.expires = deadline
            return true
        }
        if let keyboardLayout {
            guard keyboardLayout.expires < deadline else { return false }
            self.keyboardLayout?.expires = deadline
            return true
        }
        guard !inboxOpen, let banner, banner.expires < deadline else { return false }
        self.banner?.expires = deadline
        return true
    }

    mutating func presentation(now: TimeInterval) -> (NotchPresentation?, expires: TimeInterval?) {
        if let level, level.expires <= now {
            self.level = nil
        }
        if let keyboardLayout, keyboardLayout.expires <= now {
            self.keyboardLayout = nil
        }
        if let banner, banner.expires <= now {
            self.banner = nil
        }
        if let downloadNoticeUntil, downloadNoticeUntil <= now { self.downloadNoticeUntil = nil }

        if isDraggingFiles { return (.transfers(transfers), nil) }
        if let level {
            return (.level(level.indicator), level.expires)
        }
        if let keyboardLayout {
            return (.keyboardLayout(keyboardLayout.change), keyboardLayout.expires)
        }
        let privateHover = openPanel == .hoverInbox || openPanel == .hoverTransfers
        if privatePreviews && (privateHover || banner != nil || (openPanel == nil && downloadNoticeUntil != nil)) {
            return (.summary(notices: inbox.count, files: transfers.files.count,
                             downloads: transfers.downloads.count, feedback: transfers.feedback),
                    privateHover ? nil : (banner?.expires ?? downloadNoticeUntil))
        }
        if inboxOpen {
            if let newestFirst { return (.inbox(newestFirst), nil) }
            let snapshot = Array(inbox.reversed())
            newestFirst = snapshot
            return (.inbox(snapshot), nil)
        }
        if let banner {
            return (.notification(banner.notice), banner.expires)
        }
        if openPanel == .controls || openPanel == .hoverControls { return (.controls, nil) }
        if openPanel == .transfers || openPanel == .hoverTransfers { return (.transfers(transfers), nil) }
        if let downloadNoticeUntil { return (.transfers(transfers), downloadNoticeUntil) }
        return (nil, nil)
    }
}
