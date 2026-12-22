import AppKit
import QuartzCore

struct PanelRecoveryBudget {
    private var lastAttempt: TimeInterval?

    mutating func take(now: TimeInterval) -> Bool {
        if let lastAttempt, now - lastAttempt < 2 { return false }
        lastAttempt = now
        return true
    }
}

/// An ordered window can be fully covered during a Spaces gesture. Replacing it
/// in that state creates another covered window and can disable the media keys.
struct PanelVisibility {
    enum Action { case confirmed, wait, covered, replace, fail }
    private var confirmed = false
    private var coveredSince: TimeInterval?

    mutating func check(ordered: Bool, visible: Bool, onActiveSpace: Bool,
                        now: TimeInterval, afterGrace: Bool) -> Action {
        guard ordered else { return .fail }
        if visible {
            confirmed = true
            coveredSince = nil
            return .confirmed
        }
        if !onActiveSpace { return .replace }
        if coveredSince == nil { coveredSince = now }
        if !afterGrace { return .wait }
        // A held key can prolong the same presentation. Don't suppress
        // system feedback indefinitely if subsequent checks keep failing.
        if confirmed, let coveredSince, now - coveredSince < 1 { return .covered }
        return .fail
    }
}

@MainActor
final class NotchPanel: NSObject {
    private static let appKitSpaces: NSWindow.CollectionBehavior = [
        .canJoinAllSpaces, .canJoinAllApplications, .stationary, .ignoresCycle
    ]
    private var window = NotchPanel.makeWindow()
    private let viewport = HoverViewport()
    private let chrome = NotchChrome()
    private var notchDepth: CGFloat = 0
    private var notchWidth: CGFloat?
    private var presentation: NotchPresentation?
    private var size = NSSize.zero
    private var indicator: LevelView?
    private var layoutHUD: KeyboardLayoutView?
    private var content: NotchContent?
    private var contentHeight: NSLayoutConstraint?
    private var contentWidth: NSLayoutConstraint?
    private var outgoingContent: NotchContent?
    private var anchor = NSPoint.zero
    private var animation: Task<Void, Never>?
    private var visibilityCheck: Task<Void, Never>?
    private var recovery = PanelRecoveryBudget()
    private var visibility = PanelVisibility()
    var topBandChanged: ((IslandTopBand?) -> Void)?
    var visibilityFailed: ((NotchPresentation) -> Void)?
    private var isLaunchingApplication = false

    var visibilityChanged: ((Bool) -> Void)?
    var controlsChanged: ((NotchControls) -> Void)?
    var removeNotice: ((UUID) -> Void)?
    var clearNotices: (() -> Void)?
    var hoverChanged: ((Bool) -> Void)?
    var inboxGestureEnded: (() -> Void)?
    private var swipeTimeout: Timer?
    var enableDownloads: (() -> Void)?
    var receiveDrop: ((NSPasteboard) -> Bool)? {
        didSet {
            viewport.receiveDrop = receiveDrop
            transferView?.acceptsDrops = receiveDrop != nil
        }
    }
    var canAcceptFiles: (() -> Bool)? { didSet { viewport.canAcceptFiles = canAcceptFiles } }
    var dragHover: ((Bool) -> Void)?
    var addFiles: (() -> Void)?
    var removeFiles: ((Set<URL>) -> Void)?
    var fileError: ((String) -> Void)?
    var openTransfers: (() -> Void)?
    var requestAccess: (() -> Void)?
    private var bookmark = ShelfBookmark()
    private var pendingBookmark: ShelfBookmark?
    private var keyboardOwner: pid_t?
    private var keyboardRequested = false
    private var feedbackTask: Task<Void, Never>?
    private let feedback = NSTextField(labelWithString: "")
    private var acceptsKeyboard = false
    var fileDragChanged: ((Bool) -> Void)?
    private var repositionAfterFileDrag = false
    private var controls: NotchControls?
    private var inbox: InboxCards?
    private var transferView: TransferView?
    private weak var clearInboxButton: OverlayButton?

    var beginAdjustment: ((LevelControl) -> ((Float) -> Bool)?)?
    var holdsLevel: Bool {
        guard presentation?.isMediaHUD == true, let indicator, window.isVisible else { return false }
        return containsPointer || (indicator.isAdjusting && NSEvent.pressedMouseButtons & 1 != 0)
    }
    var isScrubbing: Bool { controls?.isScrubbing == true }
    var isHandlingInboxGesture: Bool { inbox?.isHandlingGesture == true }
    var containsPointer: Bool { window.isVisible && window.frame.contains(NSEvent.mouseLocation) }
    private var isDraggingFiles: Bool { transferView?.isDraggingFiles == true }

    func pauseForFileDrag() {
        guard presentation != nil else { return }
        cancelVisibilityCheck()
        if animation != nil {
            repositionAfterFileDrag = true
            stopAnimation()
        }
    }

    func resumeAfterIncomingDrag(screenChanged: Bool) {
        if screenChanged || repositionAfterFileDrag {
            repositionAfterFileDrag = false
            reposition()
        }
        updateControls()
        verifyVisibility()
    }

    func updateControls() {
        guard presentation == .controls, let controls else { return }
        controlsChanged?(controls)
        let height = controls.panelHeight
        if size.height != height {
            size.height = height
            contentHeight?.constant = height
            if window.isVisible { transition(show: true) }
        }
    }

    var openInbox: (() -> Void)?
    var dismiss: (() -> Void)?
    var appearanceOptions = PanelAppearance() {
        didSet {
            if case .level(let level) = presentation, let indicator,
               updateLevel(level, in: indicator, animated: false), window.isVisible {
                transition(show: true)
            }
        }
    }

    override init() {
        super.init()
        viewport.hover = { [weak self] in self?.hoverChanged?($0) }
        viewport.dragHover = { [weak self] inside in
            self?.chrome.setDropTarget(inside)
            self?.dragHover?(inside)
        }
        chrome.clipsToBounds = true
        viewport.clipsToBounds = true
        chrome.frame = viewport.bounds
        chrome.autoresizingMask = [.width, .height]
        viewport.addSubview(chrome)
        feedback.wantsLayer = true
        feedback.layer?.backgroundColor = NSColor.black.cgColor
        feedback.layer?.cornerRadius = 9
        feedback.textColor = .white
        feedback.alignment = .center
        feedback.font = .systemFont(ofSize: 13, weight: .medium)
        feedback.isHidden = true
        feedback.translatesAutoresizingMaskIntoConstraints = false
        chrome.addSubview(feedback)
        NSLayoutConstraint.activate([
            feedback.centerXAnchor.constraint(equalTo: chrome.centerXAnchor),
            feedback.centerYAnchor.constraint(equalTo: chrome.centerYAnchor),
            feedback.widthAnchor.constraint(equalTo: chrome.widthAnchor, constant: -24)
        ])
        attachViewport()
    }

    private static func makeWindow() -> OverlayWindow {
        let window = OverlayWindow(
            contentRect: NSRect(x: 0, y: 0, width: 254, height: 39),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true
        )
        window.isReleasedWhenClosed = false
        window.backgroundColor = .clear
        window.isOpaque = false
        window.hasShadow = false
        window.hidesOnDeactivate = false
        window.isMovable = false
        window.animationBehavior = .none
        window.isFloatingPanel = true
        // The panel remains below the menu bar, at the established all-Spaces level.
        window.level = .screenSaver
        window.collectionBehavior = appKitSpaces
        return window
    }

    private func attachViewport() {
        window.command = { [weak self] event in
            guard let self, !isDraggingFiles else { return false }
            let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
            if event.keyCode == 53 && flags.isEmpty { dismiss?(); return true }
            guard let view = transferView else { return false }
            if flags == .command, event.charactersIgnoringModifiers?.lowercased() == "a" {
                view.shelf.selectAllFiles()
                return true
            }
            if flags.isEmpty, event.keyCode == 51 || event.keyCode == 117 {
                view.discardFiles()
                return true
            }
            return false
        }
        window.scroll = { [weak self] event in
            guard let self, case .inbox = presentation, let inbox else { return false }
            let wasHandlingGesture = inbox.isHandlingGesture
            let handled = inbox.handleScroll(event, remove: removeNotice, close: dismiss)
            if inbox.isHandlingGesture {
                // AppKit may omit .ended when a gesture crosses windows or Spaces.
                if let swipeTimeout {
                    swipeTimeout.fireDate = Date(timeIntervalSinceNow: 1)
                } else {
                    let timer = Timer(timeInterval: 1, target: self, selector: #selector(expireSwipe), userInfo: nil, repeats: false)
                    swipeTimeout = timer
                    RunLoop.main.add(timer, forMode: .common)
                }
            } else if wasHandlingGesture {
                swipeTimeout?.invalidate()
                swipeTimeout = nil
                inboxGestureEnded?()
            }
            return handled
        }
        window.contentView = viewport
    }

    @objc private func expireSwipe() {
        swipeTimeout = nil
        guard let inbox, inbox.isHandlingGesture else { return }
        inbox.cancelSwipe()
        inboxGestureEnded?()
    }

    func requestKeyboardFocus() {
        keyboardRequested = true
    }

    private func updateKeyboardFocus() {
        let eligible = acceptsKeyboard && (transferView != nil || controls != nil || inbox != nil)
        if !eligible {
            if window.isKeyWindow {
                keyboardOwner = acceptsKeyboard ? NSWorkspace.shared.frontmostApplication?.processIdentifier : nil
                window.resignKey()
            }
            window.keyboardEnabled = false
            if !acceptsKeyboard { keyboardRequested = false; keyboardOwner = nil }
            return
        }
        window.keyboardEnabled = true
        let owner = keyboardOwner
        keyboardOwner = nil
        guard keyboardRequested || (owner != nil && owner == NSWorkspace.shared.frontmostApplication?.processIdentifier) else { return }
        keyboardRequested = false
        window.makeKey()
        if let table = transferView?.shelf.documentView {
            window.makeFirstResponder(table)
        } else {
            window.selectNextKeyView(nil)
        }
    }

    func show(_ next: NotchPresentation, keyboard: Bool = false) {
        acceptsKeyboard = keyboard
        defer { if presentation != nil { updateKeyboardFocus() } }
        let isReturning = presentation == nil
        let changed = next != presentation
        let changedHUD = next.isMediaHUD != (presentation?.isMediaHUD == true)
        if changedHUD || isReturning || !window.isVisible || (changed && !next.isMediaHUD) {
            cancelVisibilityCheck()
            visibility = PanelVisibility()
        }
        presentation = next
        if changed { trace("panel", "show \(next.diagnosticKind)") }
        let replacedContent = changed && updateContent(next)
        if !window.isVisible {
            guard updateAnchor() else {
                trace("panel", "show failed: no available screen")
                reportVisibilityFailure()
                return
            }
            transition(show: true, opening: true)
            window.orderFrontRegardless()
            trace("panel", "ordered front \(windowState())")
            verifyVisibility()
            visibilityChanged?(true)
            controls?.animateAppearance()
            return
        }
        if isReturning || replacedContent {
            transition(show: true)
            controls?.animateAppearance()
        }
        if changedHUD || isReturning || visibilityAction() != .confirmed { verifyVisibility() }
    }

    private func cancelVisibilityCheck() {
        visibilityCheck?.cancel()
        visibilityCheck = nil
    }

    private func reportVisibilityFailure() {
        guard let failed = presentation else { return }
        trace("panel", "visibility failed \(failed.diagnosticKind) \(windowState())")
        presentation = nil
        acceptsKeyboard = false
        updateKeyboardFocus()
        cancelVisibilityCheck()
        stopAnimation()
        inbox?.cancelSwipe()
        finishHiding()
        visibilityFailed?(failed)
    }

    private func visibilityAction(afterGrace: Bool = false) -> PanelVisibility.Action {
        let visible = window.occlusionState.contains(.visible)
        // Avoid a Space lookup on every volume repeat while the HUD is visible.
        return visibility.check(ordered: window.isVisible, visible: visible,
                                onActiveSpace: visible || window.isOnActiveSpace,
                                now: ProcessInfo.processInfo.systemUptime, afterGrace: afterGrace)
    }

    private func verifyVisibility() {
        guard visibilityCheck == nil, presentation != nil, !isDraggingFiles else { return }
        visibilityCheck = Task { [weak self] in
            defer { if !Task.isCancelled { self?.visibilityCheck = nil } }
            do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
            guard !Task.isCancelled, let self, presentation != nil, !isDraggingFiles else { return }
            var action = visibilityAction()
            if action == .wait {
                trace("panel", "waiting for occlusion to clear \(windowState())")
                do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
                guard !Task.isCancelled, presentation != nil, !isDraggingFiles else { return }
                action = visibilityAction(afterGrace: true)
            }
            switch action {
            case .confirmed:
                trace("panel", "visible confirmed \(windowState())")
                visibilityChanged?(true)
                return
            case .covered:
                trace("panel", "previously visible panel temporarily covered \(windowState())")
                return
            case .fail, .wait:
                reportVisibilityFailure()
                return
            case .replace:
                break
            }
            guard recovery.take(now: ProcessInfo.processInfo.systemUptime) else {
                trace("panel", "offscreen, recovery cooling down \(windowState())")
                reportVisibilityFailure()
                return
            }
            trace("panel", "offscreen, replacing stale window \(windowState())")
            visibility = PanelVisibility()
            recreateWindow()
            do { try await Task.sleep(for: .milliseconds(220)) } catch { return }
            guard !Task.isCancelled, presentation != nil, !isDraggingFiles else { return }
            let displayed = visibilityAction(afterGrace: true) == .confirmed
            trace("panel", "recovery result displayed=\(displayed) \(windowState())")
            if displayed {
                visibilityChanged?(true)
            } else {
                reportVisibilityFailure()
            }
        }
    }

    /// Reordering a window that has been assigned to the wrong Space may retain that assignment.
    /// Replace the window while retaining the existing viewport, history, and controls.
    private func recreateWindow() {
        stopAnimation()
        let previous = window
        let oldNumber = previous.windowNumber
        let hadFocus = previous.isKeyWindow
        previous.orderOut(nil)
        previous.scroll = nil
        previous.contentView = nil
        window = Self.makeWindow()
        attachViewport()
        previous.close()
        if hadFocus { keyboardRequested = true }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        restoreExpandedOutline()
        window.ignoresMouseEvents = false
        window.orderFrontRegardless()
        finishShowing()
        CATransaction.commit()
        updateKeyboardFocus()
        trace("panel", "window replaced old=\(oldNumber) new=\(window.windowNumber)")
    }

    func activeSpaceChanged() {
        guard presentation != nil else { return }
        trace("panel", "active Space changed \(windowState())")
        cancelVisibilityCheck()
        verifyVisibility()
    }

    func hide() {
        guard presentation != nil else { return }
        indicator?.cancelAdjustment()
        trace("panel", "hide \(windowState())")
        presentation = nil
        acceptsKeyboard = false
        updateKeyboardFocus()
        cancelVisibilityCheck()
        inbox?.cancelSwipe()
        controls?.stop()
        if window.isVisible {
            transition(show: false)
        } else {
            finishHiding()
        }
    }

    func reposition() {
        guard presentation != nil else { return }
        guard !isDraggingFiles else {
            repositionAfterFileDrag = true
            return
        }
        guard updateAnchor() else {
            trace("panel", "reposition failed: no available screen")
            cancelVisibilityCheck()
            stopAnimation()
            window.orderOut(nil)
            visibilityChanged?(false)
            reportVisibilityFailure()
            return
        }
        if let inbox {
            inbox.visibleRows = inboxRowLimit
            let height = inbox.windowHeight
            if height != size.height {
                size.height = height
                contentHeight?.constant = height
            }
        }
        // A screen geometry change invalidates the old mask coordinates and animation.
        stopAnimation()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        restoreExpandedOutline()
        window.alphaValue = 1
        window.ignoresMouseEvents = false
        if !window.isVisible {
            window.orderFrontRegardless()
            visibilityChanged?(true)
        }
        finishShowing()
        CATransaction.commit()
    }

    func close() {
        trace("panel", "close \(windowState())")
        presentation = nil
        acceptsKeyboard = false
        updateKeyboardFocus()
        cancelVisibilityCheck()
        controls?.stop()
        stopAnimation()
        repositionAfterFileDrag = false
        topBandChanged?(nil)
        window.orderOut(nil)
        visibilityChanged?(false)
    }

    func diagnosticState() async -> String {
        let local = windowState()
        let id = window.windowNumber
        // Await a single query at a time. Never queue another sample behind a slow WindowServer.
        let remote = await Task.detached(priority: .utility) { Self.serverWindowState(id: id) }.value
        return local + " " + remote
    }

    nonisolated static func coordinate(_ value: Double) -> String {
        Int(exactly: value.rounded()).map(String.init) ?? "?"
    }

    private func windowState() -> String {
        let frame = window.frame
        let appFrame = [frame.minX, frame.minY, frame.width, frame.height].map { Self.coordinate(Double($0)) }.joined(separator: ",")
        let state = [
            "window=\(window.windowNumber)",
            "requestedVisible=\(presentation != nil)",
            "ordered=\(window.isVisible)",
            "occlusionVisible=\(window.occlusionState.contains(.visible))",
            "onActiveSpace=\(window.isOnActiveSpace)",
            "appFrame=\(appFrame)",
            "appAlpha=\(String(format: "%.2f", window.alphaValue))",
            "level=\(window.level.rawValue)"
        ]
        return state.joined(separator: " ")
    }

    nonisolated private static func serverWindowState(id: Int) -> String {
        guard id > 0 else { return "serverWindow=unavailable" }
        // Core Graphics expects raw window IDs in a CFArray without object callbacks.
        var value = UnsafeRawPointer(bitPattern: id)
        guard let ids = CFArrayCreate(kCFAllocatorDefault, &value, 1, nil),
              let info = (CGWindowListCreateDescriptionFromArray(ids) as? [[String: Any]])?.first else {
            return "serverWindow=unavailable"
        }
        let onscreen = (info[kCGWindowIsOnscreen as String] as? Bool) ?? false
        let bounds = info[kCGWindowBounds as String] as? [String: Double]
        let frame = ["X", "Y", "Width", "Height"].map {
            bounds?[$0].map(coordinate) ?? "?"
        }.joined(separator: ",")
        return "serverOnscreen=\(onscreen) serverFrame=\(frame)"
    }

    private var reducedMotion: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    private var preferredScreen: NSScreen? {
        NSScreen.screens.first(where: { $0.safeAreaInsets.top > 0 }) ?? NSScreen.main
    }

    private var inboxRowLimit: Int {
        guard let screen = preferredScreen else { return 7 }
        let usable = screen.frame.height - screen.safeAreaInsets.top - 100
        return min(7, max(1, Int(usable / InboxCards.rowPitch)))
    }

    private func updateAnchor() -> Bool {
        guard let screen = preferredScreen else {
            return false
        }
        notchDepth = screen.safeAreaInsets.top
        let hasNotch = notchDepth > 0
        let edges = (screen.auxiliaryTopLeftArea, screen.auxiliaryTopRightArea)
        let seamWidth = edges.0.flatMap { left in edges.1.map { max(1, $0.minX - left.maxX) } } ?? 120
        notchWidth = hasNotch ? seamWidth : nil
        let center = edges.0.flatMap { left in edges.1.map { (left.maxX + $0.minX) / 2 } } ?? screen.frame.midX
        let top = hasNotch ? screen.frame.maxY - screen.safeAreaInsets.top : screen.visibleFrame.maxY - 7
        anchor = NSPoint(x: center, y: top)
        return true
    }

    private var collapsedPose: IslandPose {
        IslandPose(width: 14, height: notchDepth > 0 ? -notchDepth / 2 : 2)
    }
    private var expandedPose: IslandPose {
        IslandPose(width: IslandSilhouette.expandedWidth(contentWidth: size.width, notchWidth: notchWidth),
                   height: size.height)
    }
    private var expandedCanvas: CGSize { CGSize(width: expandedPose.width, height: size.height) }

    private func placeCanvas(_ size: CGSize) {
        let frame = IslandSilhouette.panelFrame(anchor: anchor, canvas: size)
        if window.frame != frame { window.setFrame(frame, display: false) }
    }

    private func outline(for pose: IslandPose, in canvas: CGSize) -> CGPath {
        IslandSilhouette.outline(pose: pose, in: canvas, notchDepth: notchDepth)
    }

    private func transition(show: Bool, opening: Bool = false) {
        stopAnimation()
        window.ignoresMouseEvents = !show
        let reduce = reducedMotion
        let target = show ? expandedPose : collapsedPose
        let oldCanvas = window.frame.size
        let current = opening ? collapsedPose : chrome.visiblePose(in: oldCanvas) ?? expandedPose
        let duration: TimeInterval
        if reduce {
            duration = 0.16
        } else if case .keyboardLayout = presentation {
            duration = opening ? 0.22 : 0.16
        } else {
            duration = presentation?.isMediaHUD == true ? 0.22 : (opening ? 0.32 : (show ? 0.24 : 0.20))
        }
        let moves = !reduce && current != target
        // Give Core Animation one surface for the whole transition. Resizing and relaying out
        // a WindowServer window once per frame can skip the reveal on busy desktops.
        let padding: CGFloat = moves && show ? 1.06 : 1
        let canvas = reduce ? (show ? expandedCanvas : oldCanvas) : CGSize(
            width: ceil(max(current.width, target.width) * padding),
            height: ceil(max(1, current.height, target.height) * padding)
        )
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        placeCanvas(canvas)
        let finalPath = outline(for: reduce ? expandedPose : target, in: canvas)
        let frames: [CGPath] = moves ? (0...32).map { frame in
            let progress = CGFloat(frame) / 32
            return outline(for: IslandPose.between(current, target, progress: progress, opening: show), in: canvas)
        } : []
        chrome.setOutline(finalPath, through: frames, duration: duration)
        let opacityFrom: Float = reduce ? (opening ? 0 : chrome.visualOpacity) : 1
        let opacityTo: Float = reduce && !show ? 0 : 1
        chrome.fade(from: opacityFrom, to: opacityTo, duration: reduce ? duration : 0)
        publishTopBand(path: finalPath, frames: frames, canvas: canvas, duration: duration,
                       opacityFrom: opacityFrom, opacityTo: opacityTo)
        let enterShift: CGFloat = reduce || layoutHUD != nil ? 0 : (opening ? 9 : 5)
        content?.animate(visible: show, shift: enterShift, duration: duration, delay: moves && show ? duration * 0.16 : 0)
        outgoingContent?.animate(visible: false, shift: reduce ? 0 : 4, duration: duration * 0.55, delay: 0)
        CATransaction.commit()
        animation = Task { [weak self] in
            try? await Task.sleep(for: .seconds(duration))
            guard !Task.isCancelled, let self else { return }
            animation = nil
            if show {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                restoreExpandedOutline()
                finishShowing()
                CATransaction.commit()
            } else {
                finishHiding()
            }
        }
    }

    private func publishTopBand(path: CGPath, frames: [CGPath] = [], canvas: CGSize, duration: TimeInterval = 0,
                                opacityFrom: Float = 1, opacityTo: Float = 1) {
        guard notchDepth > 0 else { topBandChanged?(nil); return }
        let band = IslandTopBand(frame: IslandSilhouette.menuBarFrame(anchor: anchor, canvas: canvas, notchDepth: notchDepth),
                                 path: IslandSilhouette.menuBarPath(path, canvas: canvas),
                                 frames: frames.map { IslandSilhouette.menuBarPath($0, canvas: canvas) },
                                 duration: duration, opacityFrom: opacityFrom, opacityTo: opacityTo)
        topBandChanged?(band)
    }

    private func restoreExpandedOutline() {
        let canvas = expandedCanvas
        placeCanvas(canvas)
        let path = outline(for: expandedPose, in: canvas)
        chrome.setOutline(path)
        chrome.fade(from: 1, to: 1, duration: 0)
        publishTopBand(path: path, canvas: canvas)
    }

    private func stopAnimation() {
        animation?.cancel()
        animation = nil
    }

    private func finishShowing() {
        chrome.layoutSubtreeIfNeeded()
        if let mark = pendingBookmark, let transferView {
            transferView.shelf.restoreScroll(mark)
            pendingBookmark = nil
        }
        trace("panel", "animation finished \(windowState()) contentArea=\(chrome.contentArea.frame) notchDepth=\(notchDepth)")
        if presentation != nil && visibilityAction() != .confirmed { verifyVisibility() }
        content?.settle()
        outgoingContent?.removeFromSuperview()
        outgoingContent = nil
    }

    private func finishHiding() {
        feedback.isHidden = true
        viewport.resetDrop()
        window.orderOut(nil)
        topBandChanged?(nil)
        content?.removeFromSuperview()
        outgoingContent?.removeFromSuperview()
        content = nil
        contentWidth = nil
        contentHeight = nil
        outgoingContent = nil
        controls?.stop()
        controls = nil
        indicator?.cancelAdjustment()
        indicator = nil
        layoutHUD = nil
        swipeTimeout?.invalidate()
        swipeTimeout = nil
        inbox = nil
        if let transferView {
            bookmark = pendingBookmark ?? transferView.shelf.bookmark
            bookmark.selection = Set(transferView.shelf.selectedFiles)
            pendingBookmark = nil
        }
        transferView = nil
        hoverChanged?(false)
        visibilityChanged?(false)
    }

    func forgetShelfSelection() {
        bookmark = ShelfBookmark()
        pendingBookmark = nil
    }

    private func updateContent(_ presentation: NotchPresentation) -> Bool {
        feedback.isHidden = true
        if case .keyboardLayout(let change) = presentation, let layoutHUD {
            layoutHUD.update(change, animated: !reducedMotion)
            let width = layoutHUD.panelWidth
            guard size.width != width else { return false }
            size.width = width
            contentWidth?.constant = width
            return true
        }
        if case .transfers(let state) = presentation, let transferView {
            transferView.update(state)
            let height = transferView.panelHeight
            guard size.height != height else { return false }
            size.height = height
            contentHeight?.constant = height
            return true
        }
        if case .inbox(let notices) = presentation, let inbox {
            inbox.update(notices, opening: false)
            clearInboxButton?.isHidden = notices.isEmpty
            let height = inbox.windowHeight
            guard size.height != height else { return false }
            size.height = height
            contentHeight?.constant = height
            return true
        }
        if case .level(let level) = presentation, let indicator {
            return updateLevel(level, in: indicator, animated: window.isVisible && !reducedMotion)
        }

        if let content, content.visualOpacity >= (outgoingContent?.visualOpacity ?? 0) {
            outgoingContent?.removeFromSuperview()
            content.isInteractive = false
            outgoingContent = content
        } else {
            content?.removeFromSuperview()
        }
        controls?.stop()
        controls = nil
        inbox?.cancelSwipe()
        swipeTimeout?.invalidate()
        swipeTimeout = nil
        inbox = nil
        if let transferView {
            bookmark = pendingBookmark ?? transferView.shelf.bookmark
            bookmark.selection = Set(transferView.shelf.selectedFiles)
            pendingBookmark = nil
        }
        transferView = nil
        indicator?.cancelAdjustment()
        indicator = nil
        layoutHUD = nil
        let view: NSView
        let verticalInset: CGFloat
        var horizontalInset: CGFloat = 18
        switch presentation {
        case .level(let level):
            let showsNumber = appearanceOptions.showsNumber(for: level.control)
            let style = appearanceOptions.indicatorStyle
            size = NSSize(width: LevelView.panelWidth(showsNumber: showsNumber, style: style), height: 39)
            let levelView = LevelView(level, showsNumber: showsNumber, style: style)
            levelView.beginAdjustment = { [weak self, weak levelView] control in
                guard let self, self.indicator === levelView, case .level(let current) = self.presentation,
                      current.control == control else { return nil }
                return beginAdjustment?(control)
            }
            indicator = levelView
            view = levelView
            verticalInset = 8
        case .keyboardLayout(let change):
            let keyboard = KeyboardLayoutView(change, animated: !reducedMotion)
            layoutHUD = keyboard
            size = NSSize(width: keyboard.panelWidth, height: 39)
            view = keyboard
            verticalInset = 7
            horizontalInset = KeyboardLayoutView.inset
        case .summary(let notices, let files, let downloads, let message):
            let messages = OverlayButton(title: "Уведомления · \(notices)", target: self, action: #selector(revealInbox))
            let items = OverlayButton(title: "Файлы · \(files)", target: self, action: #selector(revealFiles))
            items.toolTip = "Загрузок — \(downloads)"
            let summary = stack([messages, items], spacing: 10)
            summary.distribution = .fillEqually
            summary.appearance = NSAppearance(named: .darkAqua)
            if let message {
                let info = label(message, size: 12, muted: true)
                info.alignment = .center
                let rows = NSStackView(views: [summary, info])
                rows.orientation = .vertical
                rows.spacing = 8
                summary.widthAnchor.constraint(equalTo: rows.widthAnchor).isActive = true
                summary.heightAnchor.constraint(equalToConstant: 28).isActive = true
                view = rows
            } else {
                view = summary
            }
            size = NSSize(width: 360, height: message == nil ? 52 : 84)
            verticalInset = 12
        case .controls:
            let controls = NotchControls()
            self.controls = controls
            controlsChanged?(controls)
            size = NSSize(width: 360, height: controls.panelHeight)
            view = controls
            verticalInset = 12
        case .notification(let notice):
            size = NSSize(width: 330, height: 66)
            view = NotificationRow(notice, openInbox: openInbox, openApplication: { [weak self] url in
                self?.openNotificationApplication(at: url)
            })
            verticalInset = 0
            horizontalInset = 0
        case .inbox(let notices):
            let inbox = InboxCards { [weak self] url in self?.openNotificationApplication(at: url) }
            inbox.dismissNotice = { [weak self] in self?.removeNotice?($0) }
            inbox.requestAccess = { [weak self] in self?.requestAccess?() }
            inbox.visibleRows = inboxRowLimit
            self.inbox = inbox
            inbox.update(notices, opening: true)
            size = NSSize(width: 360, height: inbox.windowHeight)
            view = makeInbox(inbox)
            verticalInset = 12
        case .transfers(let state):
            let transfers = TransferView()
            transfers.acceptsDrops = receiveDrop != nil
            transfers.close = { [weak self] in self?.dismiss?() }
            transfers.enableDownloads = { [weak self] in self?.enableDownloads?() }
            transfers.addFiles = { [weak self] in self?.addFiles?() }
            transfers.removeFiles = { [weak self] in self?.removeFiles?($0) }
            transfers.shareUnavailable = { [weak self] in self?.fileError?("AirDrop сейчас недоступен") }
            transfers.dragChanged = { [weak self] dragging in
                guard let self else { return }
                if dragging {
                    self.pauseForFileDrag()
                    self.fileDragChanged?(true)
                } else {
                    // Finish the AppKit dragging callback before changing or removing the source view.
                    DispatchQueue.main.async { [weak self] in
                        guard let self else { return }
                        if self.repositionAfterFileDrag {
                            self.repositionAfterFileDrag = false
                            self.reposition()
                        }
                        self.fileDragChanged?(false)
                    }
                }
            }
            transfers.update(state)
            transfers.shelf.restore(bookmark)
            if let top = bookmark.first, state.files.contains(top) { pendingBookmark = bookmark }
            transferView = transfers
            size = NSSize(width: 360, height: transfers.panelHeight)
            view = transfers
            verticalInset = 12
        }
        let container = NotchContent()
        container.prepare()
        container.translatesAutoresizingMaskIntoConstraints = false
        chrome.contentArea.addSubview(container)
        let width = container.widthAnchor.constraint(equalToConstant: size.width)
        let height = container.heightAnchor.constraint(equalToConstant: size.height)
        contentHeight = height
        NSLayoutConstraint.activate([
            container.centerXAnchor.constraint(equalTo: chrome.contentArea.centerXAnchor),
            container.topAnchor.constraint(equalTo: chrome.contentArea.topAnchor),
            width,
            height
        ])
        container.pin(view, vertical: verticalInset, horizontal: horizontalInset)
        content = container
        contentWidth = width
        return true
    }

    private func updateLevel(_ level: LevelIndicator, in indicator: LevelView, animated: Bool) -> Bool {
        let showsNumber = appearanceOptions.showsNumber(for: level.control)
        let style = appearanceOptions.indicatorStyle
        let width = LevelView.panelWidth(showsNumber: showsNumber, style: style)
        indicator.update(level, showsNumber: showsNumber, style: style, animated: animated)
        guard width != size.width else { return false }
        size.width = width
        contentWidth?.constant = width
        return true
    }

    @objc private func revealInbox() { openInbox?() }
    @objc private func revealFiles() { openTransfers?() }

    private func makeInbox(_ cards: InboxCards) -> NSView {
        let header = NSView()
        let heading = label("Уведомления", size: 15, weight: .semibold)
        let clear = OverlayButton(title: "Очистить всё", target: self, action: #selector(clearInbox))
        clear.bezelStyle = .accessoryBarAction
        clear.isBordered = false
        clear.attributedTitle = NSAttributedString(string: clear.title, attributes: [
            .font: NSFont.systemFont(ofSize: 11, weight: .medium),
            .foregroundColor: NSColor.white.withAlphaComponent(0.82)
        ])
        clear.setAccessibilityLabel("Очистить все уведомления")
        clear.isHidden = !cards.hasNotices
        clearInboxButton = clear
        let close = OverlayButton(image: symbol("xmark", size: 11), target: self, action: #selector(closeInbox))
        close.bezelStyle = .accessoryBarAction
        close.isBordered = false
        close.contentTintColor = .white.withAlphaComponent(0.65)
        close.setAccessibilityLabel("Закрыть уведомления")
        heading.translatesAutoresizingMaskIntoConstraints = false
        clear.translatesAutoresizingMaskIntoConstraints = false
        close.translatesAutoresizingMaskIntoConstraints = false
        header.addSubview(heading)
        header.addSubview(clear)
        header.addSubview(close)
        NSLayoutConstraint.activate([
            header.heightAnchor.constraint(equalToConstant: 24),
            heading.centerXAnchor.constraint(equalTo: header.centerXAnchor),
            heading.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            clear.leadingAnchor.constraint(equalTo: header.leadingAnchor),
            clear.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            clear.heightAnchor.constraint(equalToConstant: 24),
            close.trailingAnchor.constraint(equalTo: header.trailingAnchor),
            close.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            close.widthAnchor.constraint(equalToConstant: 24),
            close.heightAnchor.constraint(equalToConstant: 24)
        ])

        let contents = NSStackView(views: [header, cards])
        contents.orientation = .vertical
        contents.alignment = .centerX
        contents.spacing = 8
        header.widthAnchor.constraint(equalTo: contents.widthAnchor).isActive = true
        cards.widthAnchor.constraint(equalTo: contents.widthAnchor).isActive = true
        return contents
    }

    @objc private func closeInbox() {
        dismiss?()
    }

    @objc private func clearInbox() {
        guard case .inbox = presentation, let inbox, inbox.hasNotices else { return }
        inbox.cancelSwipe()
        clearNotices?()
    }

    private func openNotificationApplication(at url: URL) {
        guard !isLaunchingApplication, url.isFileURL, url.pathExtension.lowercased() == "app" else { return }
        isLaunchingApplication = true
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        Task { [weak self, weak clickedContent = content] in
            defer { self?.isLaunchingApplication = false }
            guard let clickedContent, self?.content === clickedContent, self?.presentation != nil else { return }
            do {
                _ = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
                guard let self, content === clickedContent, presentation != nil else { return }
                dismiss?()
            } catch {
                guard let self, content === clickedContent, presentation != nil else { return }
                let message = "Не удалось открыть приложение"
                feedback.stringValue = message
                feedback.isHidden = false
                announce(message, in: window)
                feedbackTask?.cancel()
                feedbackTask = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(2)) } catch { return }
                    self?.feedback.isHidden = true
                }
            }
        }
    }
}

struct InboxSwipe {
    enum Action: Equatable { case pending, scroll, drag(CGFloat), release(CGFloat), reset, close, consume }
    private enum Axis { case pending, horizontal, vertical, closed }
    private var axis = Axis.pending
    private var x: CGFloat = 0
    private var up: CGFloat = 0
    private var startedAt: TimeInterval = 0
    private var lastEvent: TimeInterval?
    private var lastMotion: (time: TimeInterval, delta: CGFloat)?
    private var velocity: CGFloat = 0
    private(set) var isTracking = false
    var eatsMomentum: Bool { axis == .horizontal || axis == .closed }
    var isClosing: Bool { axis == .closed }

    mutating func accept(phase: NSEvent.Phase, x dx: CGFloat, up dy: CGFloat, at time: TimeInterval,
                         hasCard: Bool, canClose: Bool) -> Action {
        let moving = phase.contains(.began) || phase.contains(.changed)
        if moving && (phase.contains(.began) || !isTracking) {
            self = InboxSwipe()
            isTracking = true
            startedAt = time
        }
        if phase.contains(.cancelled) {
            isTracking = false
            return eatsMomentum ? .reset : .scroll
        }
        let ended = phase.contains(.ended)
        guard isTracking, moving || ended else { return .scroll }
        if ended { isTracking = false }
        guard axis != .closed else { return .consume }

        if abs(dx) >= 0.5 {
            if let lastEvent, (0..<0.12).contains(time - lastEvent) {
                let speed = dx / max(time - lastEvent, 1.0 / 120)
                velocity = velocity * 0.25 + speed * 0.75
            } else {
                velocity = 0
            }
            lastMotion = (time, dx)
        }
        lastEvent = time
        x += dx
        up += dy
        if axis == .pending {
            if hasCard && abs(x) >= 5 && abs(x) > abs(up) * 1.2 {
                axis = .horizontal
            } else if !hasCard || (abs(up) >= 5 && abs(up) > abs(x) * 1.15) || max(abs(x), abs(up)) >= 15 {
                axis = .vertical
            }
        }
        if axis == .horizontal {
            guard ended else { return .drag(x) }
            let distance = abs(x)
            let elapsed = time - startedAt
            let followedThrough = lastMotion.map { time - $0.time <= 0.08 && x * $0.delta > 0 } ?? false
            let quickGesture = elapsed <= 0.09 && distance / max(elapsed, 1.0 / 120) >= 220
            let fastRelease = abs(velocity) >= 220 && x * velocity > 0
            let flick = distance >= 12 && followedThrough && (quickGesture || fastRelease)
            return distance >= 30 || flick ? .release(x) : .reset
        }
        if canClose && axis == .vertical && up > 36 {
            axis = .closed
            return .close
        }
        return axis == .pending && !ended ? .pending : .scroll
    }
}

final class HoverViewport: FileDropView {
    var hover: ((Bool) -> Void)?
    override init(frame: NSRect) {
        super.init(frame: frame)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.inVisibleRect, .activeAlways, .mouseEnteredAndExited],
                                       owner: self, userInfo: nil))
    }
    required init?(coder: NSCoder) { nil }
    override func mouseEntered(with event: NSEvent) { hover?(true) }
    override func mouseExited(with event: NSEvent) { hover?(false) }
}

private final class OverlayWindow: NSPanel {
    var keyboardEnabled = false
    var command: ((NSEvent) -> Bool)?
    var scroll: ((NSEvent) -> Bool)?
    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown && isKeyWindow && keyboardEnabled && command?(event) == true { return }
        if event.type == .scrollWheel && scroll?(event) == true { return }
        super.sendEvent(event)
    }

    override var canBecomeKey: Bool { keyboardEnabled }
    override var canBecomeMain: Bool { false }
}

final class OverlayButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private final class NotchContent: NSView {
    var isInteractive = true
    var visualOpacity: Float { layer?.presentation()?.opacity ?? layer?.opacity ?? 0 }

    func prepare() {
        wantsLayer = true
        layer?.opacity = 0
    }

    func settle() {
        layer?.removeAnimation(forKey: "content")
        layer?.opacity = 1
        layer?.transform = CATransform3DIdentity
    }

    func animate(visible: Bool, shift: CGFloat, duration: TimeInterval, delay: TimeInterval) {
        guard let layer else { return }
        let opacity = visualOpacity
        let currentShift = layer.presentation()?.transform.m42 ?? layer.transform.m42
        let fromShift = visible && opacity == 0 ? shift : currentShift
        let targetShift = visible ? 0 : shift
        layer.opacity = visible ? 1 : 0
        layer.transform = CATransform3DMakeTranslation(0, targetShift, 0)
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = opacity
        fade.toValue = layer.opacity
        let slide = CABasicAnimation(keyPath: "transform.translation.y")
        slide.fromValue = fromShift
        slide.toValue = targetShift
        for change in [fade, slide] {
            change.beginTime = delay
            change.duration = max(0.01, duration - delay)
            change.fillMode = .backwards
        }
        let group = CAAnimationGroup()
        group.animations = [slide, fade]
        group.duration = duration
        group.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer.add(group, forKey: "content")
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        isInteractive ? super.hitTest(point) : nil
    }
}

final class NotchChrome: NSView {
    private let silhouette = CAShapeLayer()
    private let dropOutline = CAShapeLayer()

    func setDropTarget(_ active: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dropOutline.isHidden = !active
        CATransaction.commit()
    }
    let contentArea = NSView()
    var visualOpacity: Float { layer?.presentation()?.opacity ?? layer?.opacity ?? 1 }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.mask = silhouette
        silhouette.fillColor = NSColor.white.cgColor
        contentArea.clipsToBounds = true
        contentArea.translatesAutoresizingMaskIntoConstraints = false
        addSubview(contentArea)
        dropOutline.isHidden = true
        dropOutline.fillColor = nil
        dropOutline.strokeColor = NSColor.systemCyan.cgColor
        dropOutline.lineWidth = 4
        layer?.addSublayer(dropOutline)
        NSLayoutConstraint.activate([
            contentArea.topAnchor.constraint(equalTo: topAnchor),
            contentArea.leadingAnchor.constraint(equalTo: leadingAnchor),
            contentArea.trailingAnchor.constraint(equalTo: trailingAnchor),
            contentArea.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }

    required init?(coder: NSCoder) { nil }

    func setOutline(_ path: CGPath, through frames: [CGPath] = [], duration: TimeInterval = 0) {
        dropOutline.frame = bounds
        dropOutline.path = path
        silhouette.frame = bounds
        silhouette.path = path
        silhouette.removeAnimation(forKey: "reveal")
        if !frames.isEmpty {
            let motion = CAKeyframeAnimation(keyPath: "path")
            motion.values = frames
            motion.duration = duration
            silhouette.add(motion, forKey: "reveal")
        }
    }

    func fade(from: Float, to: Float, duration: TimeInterval) {
        layer?.removeAnimation(forKey: "revealOpacity")
        layer?.opacity = to
        if duration > 0 {
            let animation = CABasicAnimation(keyPath: "opacity")
            animation.fromValue = from
            animation.toValue = to
            animation.duration = duration
            animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            layer?.add(animation, forKey: "revealOpacity")
        }
    }

    func visiblePose(in canvas: CGSize) -> IslandPose? {
        guard let path = silhouette.presentation()?.path ?? silhouette.path else { return nil }
        // Recover the visible silhouette so an interrupted animation keeps its position.
        return IslandSilhouette.visiblePose(path: path, canvas: canvas)
    }


}

final class KeyboardLayoutView: NSView {
    private let previous = label("", size: 13, weight: .semibold, muted: true)
    private let selected = label("", size: 13, weight: .bold)
    private let left = NSView()
    private let right = NSView()
    static let inset: CGFloat = 12
    private let globeWidth: CGFloat = 19
    private let spacing: CGFloat = 8
    private let arrowWidth: CGFloat = 15
    var panelWidth: CGFloat { max(166, ceil(fittingSize.width) + 2 * Self.inset) }

    init(_ change: KeyboardLayoutChange, animated: Bool = false) {
        super.init(frame: .zero)
        let globe = NSImageView(image: symbol("globe", size: 15))
        globe.contentTintColor = .white
        globe.widthAnchor.constraint(equalToConstant: globeWidth).isActive = true
        let arrow = NSImageView(image: symbol("arrow.right", size: 10))
        arrow.contentTintColor = .white.withAlphaComponent(0.55)
        arrow.widthAnchor.constraint(equalToConstant: arrowWidth).isActive = true
        for (slot, text) in [(left, previous), (right, selected)] {
            slot.wantsLayer = true
            slot.layer?.cornerRadius = 9
            slot.layer?.cornerCurve = .continuous
            slot.layer?.backgroundColor = NSColor(white: slot === right ? 0.17 : 0, alpha: 1).cgColor
            // The incoming code passes in front of the old one and the arrow.
            slot.layer?.zPosition = slot === right ? 2 : 1
            text.alignment = .center
            text.translatesAutoresizingMaskIntoConstraints = false
            slot.addSubview(text)
            NSLayoutConstraint.activate([
                slot.widthAnchor.constraint(greaterThanOrEqualToConstant: 42),
                slot.heightAnchor.constraint(equalToConstant: 25),
                text.centerXAnchor.constraint(equalTo: slot.centerXAnchor),
                text.centerYAnchor.constraint(equalTo: slot.centerYAnchor),
                text.widthAnchor.constraint(lessThanOrEqualTo: slot.widthAnchor, constant: -10)
            ])
        }
        pin(stack([globe, left, arrow, right], spacing: spacing))
        left.widthAnchor.constraint(equalTo: right.widthAnchor).isActive = true
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        update(change, animated: animated, opening: true)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func update(_ change: KeyboardLayoutChange, animated: Bool, opening: Bool = false) {
        previous.stringValue = change.previous.abbreviation
        selected.stringValue = change.selected.abbreviation
        setAccessibilityLabel("Раскладка \(change.selected.abbreviation)")
        guard let lhs = left.layer, let rhs = right.layer else { return }
        let visibleLeft = lhs.presentation() ?? lhs
        let visibleRight = rhs.presentation() ?? rhs
        // Both slots have equal width, even for three-letter input sources.
        let slotWidth = (panelWidth - 2 * Self.inset - globeWidth - arrowWidth - 3 * spacing) / 2
        let distance = slotWidth + arrowWidth + 2 * spacing
        let offset = max(0, min(distance, distance + visibleRight.transform.m41))
        let leftColor = visibleLeft.backgroundColor
        let rightColor = visibleRight.backgroundColor
        for layer in [lhs, rhs] { layer.removeAnimation(forKey: "layoutSwap") }
        guard animated, offset > 0.5 else { return }
        let duration = 0.24 * max(0.35, Double(offset / distance))
        let start = CACurrentMediaTime() + (opening ? 0.085 : 0)
        for (layer, x, color) in [(lhs, offset, rightColor), (rhs, -offset, leftColor)] {
            let slide = CABasicAnimation(keyPath: "transform.translation.x")
            slide.fromValue = x
            slide.toValue = 0
            let tint = CABasicAnimation(keyPath: "backgroundColor")
            tint.fromValue = color
            tint.toValue = layer.backgroundColor
            let group = CAAnimationGroup()
            slide.duration = duration
            tint.duration = duration
            group.animations = [slide, tint]
            group.duration = duration
            group.beginTime = layer.convertTime(start, from: nil)
            group.fillMode = .backwards
            group.timingFunction = CAMediaTimingFunction(controlPoints: 0.35, 0, 0.2, 1)
            layer.add(group, forKey: "layoutSwap")
        }
    }
}

final class LevelView: NSView {
    var beginAdjustment: ((LevelControl) -> ((Float) -> Bool)?)?
    var isAdjusting: Bool { bar.isAdjusting }
    func cancelAdjustment() { bar.cancelAdjustment() }
    private static let numberWidth: CGFloat = 56
    private static let spacing: CGFloat = 9

    static func panelWidth(showsNumber: Bool, style: IndicatorStyle) -> CGFloat {
        (style == .bar ? 180 : 108) + (showsNumber ? numberWidth + spacing : 0)
    }

    private let icon = NSImageView()
    private let bar = LevelBar()
    private let value = label("", size: 11, weight: .medium, muted: true)
    private var control: LevelControl?

    init(_ level: LevelIndicator, showsNumber: Bool, style: IndicatorStyle) {
        super.init(frame: .zero)
        icon.contentTintColor = .white
        icon.widthAnchor.constraint(equalToConstant: 24).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 19).isActive = true
        bar.heightAnchor.constraint(equalToConstant: 23).isActive = true
        value.alignment = .right
        value.widthAnchor.constraint(greaterThanOrEqualToConstant: Self.numberWidth).isActive = true
        value.setContentCompressionResistancePriority(.required, for: .horizontal)
        value.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        value.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        pin(stack([icon, bar, value], spacing: Self.spacing))
        icon.setAccessibilityElement(false)
        value.setAccessibilityElement(false)
        bar.beginAdjustment = { [weak self] in
            guard let self, let control else { return nil }
            return beginAdjustment?(control)
        }
        update(level, showsNumber: showsNumber, style: style, animated: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func update(_ level: LevelIndicator, showsNumber: Bool, style: IndicatorStyle, animated: Bool) {
        icon.image = symbol(level.symbol, size: 16)
        icon.contentTintColor = level.symbol == "headphones" && (level.muted || level.value == 0) ? .white.withAlphaComponent(0.52) : .white
        let tint = level.control == .brightness
            ? NSColor(srgbRed: 1, green: 0.79, blue: 0.44, alpha: 1)
            : NSColor(srgbRed: 0.55, green: 0.80, blue: 1, alpha: 1)
        if control != level.control { bar.cancelAdjustment() }
        bar.setLevel(level.muted ? 0 : CGFloat(level.value), style: style, tint: tint,
                     animated: animated && control == level.control && level.source != .pointer && !bar.isAdjusting)
        control = level.control
        value.stringValue = level.muted ? "Без звука" : "\(Int((level.value * 100).rounded()))%"
        value.isHidden = !showsNumber
        bar.setAccessibilityLabel(level.title)
        bar.setAccessibilityValueDescription(value.stringValue)
    }
}

final class LevelBar: NSSlider {
    var beginAdjustment: (() -> ((Float) -> Bool)?)?
    private var adjust: ((Float) -> Bool)?
    private var lastTarget: Float?
    private let thumb = CALayer()
    private var hovering = false
    var isAdjusting: Bool { adjust != nil }

    override var isFlipped: Bool { false }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 23) }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func draw(_ dirtyRect: NSRect) {} // Track, fill and thumb are layer-backed.

    override func mouseEntered(with event: NSEvent) {
        hovering = true
        fill.removeAnimation(forKey: "level")
        updateThumb()
    }
    override func mouseExited(with event: NSEvent) { hovering = false; updateThumb() }

    override func mouseDown(with event: NSEvent) {
        cancelAdjustment()
        guard let write = beginAdjustment?() else { return }
        adjust = write
        updateThumb()
        updateDrag(event)
    }

    override func mouseDragged(with event: NSEvent) { updateDrag(event) }

    override func mouseUp(with event: NSEvent) {
        updateDrag(event)
        cancelAdjustment()
    }

    func cancelAdjustment() {
        adjust = nil
        lastTarget = nil
        updateThumb()
    }

    @objc private func adjustFromAccessibility() {
        guard let write = beginAdjustment?(), write(floatValue) else {
            doubleValue = Double(fill.strokeEnd)
            return
        }
    }

    private func updateDrag(_ event: NSEvent) {
        guard let adjust else { return }
        let point = convert(event.locationInWindow, from: nil)
        guard let target = Self.target(at: point, in: bounds, style: style, previous: lastTarget, current: floatValue),
              target != lastTarget else { return }
        if adjust(target) { lastTarget = target }
    }

    static func target(at point: CGPoint, in bounds: CGRect, style: IndicatorStyle,
                       previous: Float?, current: Float = 0) -> Float? {
        guard point.x.isFinite, point.y.isFinite, bounds.width > 6, bounds.height > 0 else { return nil }
        switch style {
        case .bar:
            return Float(min(1, max(0, (point.x - bounds.minX - 3) / (bounds.width - 6))))
        case .ring:
            let x = point.x - bounds.midX, y = point.y - bounds.midY
            guard hypot(x, y) >= 3 else { return nil }
            let angle = atan2(x, y) / (2 * .pi)
            let value = Float(angle < 0 ? angle + 1 : angle)
            // Do not jump between silence and full volume across twelve o'clock.
            if let previous {
                if previous - value > 0.5 { return 1 }
                if value - previous > 0.5 { return 0 }
            } else if value < 0.035 || value > 0.965 {
                return current > 0.5 ? 1 : 0
            }
            return value
        }
    }

    private func updateThumb() {
        // Keep the handle and track on the same confirmed device sample.
        let value = fill.strokeEnd
        let diameter: CGFloat = style == .ring ? 6 : 10
        let point: CGPoint
        if style == .bar {
            point = CGPoint(x: 3 + max(0, bounds.width - 6) * value, y: bounds.midY)
        } else {
            let angle = 2 * CGFloat.pi * value
            let radius = max(0, (min(bounds.width, bounds.height) - 3) / 2)
            point = CGPoint(x: bounds.midX + sin(angle) * radius, y: bounds.midY + cos(angle) * radius)
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        thumb.isHidden = !hovering && !isAdjusting
        thumb.bounds.size = CGSize(width: diameter, height: diameter)
        thumb.cornerRadius = diameter / 2
        thumb.position = point
        CATransaction.commit()
    }

    private let track = CAShapeLayer()
    private let fill = CAShapeLayer()
    private var style = IndicatorStyle.bar

    init() {
        super.init(frame: .zero)
        minValue = 0
        maxValue = 1
        isContinuous = true
        target = self
        action = #selector(adjustFromAccessibility)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.inVisibleRect, .mouseEnteredAndExited, .activeAlways],
                                       owner: self, userInfo: nil))
        wantsLayer = true
        track.strokeColor = NSColor.white.withAlphaComponent(NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast ? 0.58 : 0.38).cgColor
        for stroke in [track, fill] {
            stroke.fillColor = nil
            stroke.lineCap = .round
            layer?.addSublayer(stroke)
        }
        fill.strokeEnd = 0
        thumb.backgroundColor = NSColor.white.cgColor
        thumb.isHidden = true
        layer?.addSublayer(thumb)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        updateThumb()
        let path = CGMutablePath()
        let line: CGFloat = style == .ring ? 3 : 6
        if style == .ring {
            let center = CGPoint(x: bounds.midX, y: bounds.midY)
            let radius = max(0, (min(bounds.width, bounds.height) - line) / 2)
            path.addArc(center: center, radius: radius, startAngle: .pi / 2, endAngle: -.pi * 1.5, clockwise: true)
        } else {
            path.move(to: CGPoint(x: bounds.minX + line / 2, y: bounds.midY))
            path.addLine(to: CGPoint(x: max(bounds.minX + line / 2, bounds.maxX - line / 2), y: bounds.midY))
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for stroke in [track, fill] {
            stroke.path = path
            stroke.lineWidth = line
        }
        CATransaction.commit()
    }

    func setLevel(_ value: CGFloat, style: IndicatorStyle, tint: NSColor, animated: Bool) {
        if self.style != style { cancelAdjustment(); self.style = style; needsLayout = true }
        let target = min(1, max(0, value))
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        doubleValue = Double(target)
        fill.strokeColor = tint.cgColor
        let interpolate = animated && !hovering && !isAdjusting
        if !interpolate { fill.removeAnimation(forKey: "level") }
        if target != fill.strokeEnd {
            let start = fill.presentation()?.strokeEnd ?? fill.strokeEnd
            fill.removeAnimation(forKey: "level")
            fill.strokeEnd = target
            if interpolate, start != target {
                let animation = CABasicAnimation(keyPath: "strokeEnd")
                animation.fromValue = start
                animation.toValue = target
                animation.duration = 0.20
                animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                fill.add(animation, forKey: "level")
            }
        }
        updateThumb()
        CATransaction.commit()
    }
}

final class TransferView: NSView {
    var close: (() -> Void)?
    var enableDownloads: (() -> Void)?
    var addFiles: (() -> Void)?
    var removeFiles: ((Set<URL>) -> Void)?
    var dragChanged: ((Bool) -> Void)?
    let shelf = FileShelfView()
    private lazy var shelfHeight = shelf.heightAnchor.constraint(equalToConstant: 0)
    private let downloads = NSStackView()
    private let count = label("", size: 12, weight: .medium, muted: true)
    private let status = label("", size: 12, muted: true)
    private lazy var selectAll = OverlayButton(title: "Выбрать все", target: self, action: #selector(selectAllFiles))
    private lazy var airDrop = OverlayButton(title: "AirDrop", target: self, action: #selector(shareFiles))
    private lazy var remove = OverlayButton(title: "Убрать", target: self, action: #selector(discardFiles))
    private var state = TransferState()
    private var downloadRows = 0
    private var footer = NSStackView()
    var acceptsDrops = true { didSet { updateStatus() } }
    var panelHeight: CGFloat {
        var heights: [CGFloat] = [28]
        if !shelf.isHidden { heights.append(shelf.visibleHeight) }
        if !downloads.isHidden { heights.append(24 * CGFloat(downloadRows)) }
        if !status.isHidden { heights.append(24) }
        if !footer.isHidden { heights.append(28) }
        return 24 + heights.reduce(0, +) + 8 * CGFloat(heights.count - 1)
    }
    var isDraggingFiles: Bool { shelf.isDraggingFiles }

    init() {
        super.init(frame: .zero)
        appearance = NSAppearance(named: NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
            ? .accessibilityHighContrastDarkAqua : .darkAqua)
        func iconButton(_ name: String, _ help: String, _ action: Selector) -> OverlayButton {
            let button = OverlayButton(image: symbol(name, size: 13), target: self, action: action)
            button.setAccessibilityLabel(help)
            button.toolTip = help
            button.isBordered = false
            button.contentTintColor = .white.withAlphaComponent(0.85)
            button.widthAnchor.constraint(equalToConstant: 28).isActive = true
            button.heightAnchor.constraint(equalToConstant: 28).isActive = true
            return button
        }
        let title = label("Файлы", size: 15, weight: .semibold)
        let add = iconButton("plus", "Добавить файлы…", #selector(choose))
        let folder = iconButton("folder", "Открыть папку загрузок", #selector(openDownloads))
        let done = iconButton("xmark", "Закрыть полку", #selector(closePanel))
        let header = stack([title, count, NSView(), add, folder, done], spacing: 6)
        header.heightAnchor.constraint(equalToConstant: 28).isActive = true
        downloads.orientation = .vertical
        downloads.alignment = .leading
        downloads.spacing = 0
        shelf.dragChanged = { [weak self] in self?.dragChanged?($0) }
        shelf.selectionChanged = { [weak self] in self?.updateSelection() }
        shelfHeight.isActive = true
        selectAll.toolTip = "Выделить все файлы"
        remove.toolTip = "Убрать выбранные ссылки с полки"
        remove.setAccessibilityLabel("Убрать выбранные файлы с полки")
        for button in [selectAll, remove, airDrop] {
            button.controlSize = .small
            button.heightAnchor.constraint(equalToConstant: 28).isActive = true
        }
        footer = stack([selectAll, NSView(), remove, airDrop], spacing: 6)
        footer.heightAnchor.constraint(equalToConstant: 28).isActive = true
        status.heightAnchor.constraint(equalToConstant: 24).isActive = true
        status.alignment = .center
        let rows = [header, shelf, downloads, status, footer]
        let items = NSStackView(views: rows)
        items.orientation = .vertical
        items.alignment = .centerX
        items.spacing = 8
        for item in rows { item.widthAnchor.constraint(equalTo: items.widthAnchor).isActive = true }
        pin(items)
        update(TransferState())
    }

    required init?(coder: NSCoder) { nil }

    func update(_ next: TransferState) {
        if state.monitoring != next.monitoring || state.downloads != next.downloads || state.files.isEmpty != next.files.isEmpty {
            for row in downloads.arrangedSubviews { row.removeFromSuperview() }
            if next.monitoring == .unavailable {
                addDownloadRow(OverlayButton(title: "Повторить подключение загрузок", target: self, action: #selector(startMonitoring)))
            } else if next.monitoring == .watching {
                if next.downloads.isEmpty && next.files.isEmpty {
                    addDownloadRow(label("Нет активных загрузок", size: 12, muted: true))
                }
                for download in next.downloads.prefix(3) {
                    let name = label(download.name, size: 12, weight: .medium)
                    name.toolTip = download.name
                    name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
                    let size = download.bytes.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "Загружается…"
                    let amount = label(size, size: 11, muted: true)
                    addDownloadRow(stack([NSImageView(image: symbol("arrow.down.circle.fill", size: 13)), name, NSView(), amount],
                                         spacing: 7))
                }
                if next.downloads.count > 3 {
                    addDownloadRow(label("Ещё загрузок — \(next.downloads.count - 3)", size: 11, muted: true))
                }
            }
            downloadRows = downloads.arrangedSubviews.count
        }
        state = next
        downloads.isHidden = downloadRows == 0
        shelf.updateFiles(next.files)
        shelfHeight.constant = shelf.visibleHeight
        shelf.isHidden = next.files.isEmpty
        footer.isHidden = next.files.isEmpty
        status.isHidden = !next.files.isEmpty && next.feedback == nil
        updateSelection()
        updateStatus()
    }

    private func updateSelection() {
        let n = shelf.selectedFiles.count
        let total = state.files.count
        count.stringValue = n > 0 ? "\(n) из \(total)" : "\(total) / \(TransferState.capacity)"
        count.setAccessibilityLabel(n > 0 ? "Выбрано \(n) из \(total)" : "Свободных мест — \(state.available)")
        count.toolTip = "Свободных мест — \(state.available)"
        remove.isEnabled = n > 0
        airDrop.isEnabled = n > 0
        airDrop.title = n == 0 ? "AirDrop" : "AirDrop · \(n)"
        airDrop.toolTip = n == 0 ? "Сначала выбери файлы" : "Передать выбранные файлы"
        selectAll.isEnabled = n < total
    }

    private func updateStatus() {
        status.stringValue = state.feedback ?? (acceptsDrops ? "Перетащи файл сюда или нажми ＋" : "Нажми ＋, чтобы добавить файл")
        status.toolTip = status.stringValue
    }

    private func addDownloadRow(_ row: NSView) {
        downloads.addArrangedSubview(row)
        row.heightAnchor.constraint(equalToConstant: 24).isActive = true
        row.widthAnchor.constraint(equalTo: downloads.widthAnchor).isActive = true
    }

    @objc private func closePanel() { close?() }
    @objc private func choose() { addFiles?() }
    @objc private func startMonitoring() { enableDownloads?() }
    @objc private func selectAllFiles() { shelf.selectAllFiles() }
    @objc func discardFiles() {
        let selected = Set(shelf.selectedFiles)
        if !selected.isEmpty { removeFiles?(selected) }
    }
    @objc private func openDownloads() { NSWorkspace.shared.open(DownloadWatcher.folder) }

    var shareUnavailable: (() -> Void)?
    var share: ([URL]) -> Bool = { items in
        guard let service = NSSharingService(named: .sendViaAirDrop), service.canPerform(withItems: items) else {
            return false
        }
        service.perform(withItems: items)
        return true
    }

    @objc func shareFiles() {
        let items = shelf.selectedFiles
        guard !items.isEmpty else { return }
        if !share(items) { shareUnavailable?() }
    }
}

struct ShelfBookmark {
    var selection: Set<URL> = []
    var first: URL?
    var offset: CGFloat = 0
}

// Standard file URLs in a native drag session also support Finder and third-party drop targets.
final class FileShelfView: NSScrollView, NSTableViewDataSource, NSTableViewDelegate {
    private static let rowHeight: CGFloat = 30
    private static let rowPitch: CGFloat = 34
    private static let maxVisibleRows = 4
    private let table = FileShelfTable()
    private var files: [URL] = []
    private(set) var isDraggingFiles = false
    var dragChanged: ((Bool) -> Void)?

    var visibleHeight: CGFloat { CGFloat(min(files.count, Self.maxVisibleRows)) * Self.rowPitch }

    init() {
        super.init(frame: .zero)
        drawsBackground = false
        borderType = .noBorder
        scrollerStyle = .overlay
        scrollerKnobStyle = .light
        autohidesScrollers = true
        hasHorizontalScroller = false
        horizontalScrollElasticity = .none
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("staged-file"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.headerView = nil
        table.style = .plain
        table.backgroundColor = .clear
        table.rowHeight = Self.rowHeight
        table.intercellSpacing = CGSize(width: 0, height: Self.rowPitch - Self.rowHeight)
        table.selectionHighlightStyle = .none
        table.verticalMotionCanBeginDrag = true
        table.allowsMultipleSelection = true
        table.allowsEmptySelection = true
        table.allowsColumnSelection = false
        table.allowsColumnReordering = false
        table.allowsTypeSelect = false
        table.autoresizingMask = [.width]
        table.dataSource = self
        table.delegate = self
        table.setDraggingSourceOperationMask(.copy, forLocal: false)
        table.setDraggingSourceOperationMask([], forLocal: true)
        table.setAccessibilityLabel("Файлы в чёлке")
        table.toolTip = "Перетащи файл в другое приложение. Command или Shift — выделение нескольких файлов."
        documentView = table
    }

    required init?(coder: NSCoder) { nil }

    var selectionChanged: (() -> Void)?
    var selectedFiles: [URL] {
        table.selectedRowIndexes.compactMap { files.indices.contains($0) ? files[$0] : nil }
    }
    var bookmark: ShelfBookmark {
        let row = table.rows(in: table.visibleRect).location
        var position = ShelfBookmark(selection: Set(selectedFiles))
        if files.indices.contains(row) {
            position.first = files[row]
            position.offset = contentView.bounds.minY - table.rect(ofRow: row).minY
        }
        return position
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        table.enumerateAvailableRowViews { row, index in
            (row.view(atColumn: 0) as? FileShelfCell)?.setSelected(self.table.isRowSelected(index))
        }
        selectionChanged?()
    }

    func restore(_ mark: ShelfBookmark) {
        let rows = IndexSet(files.indices.filter { mark.selection.contains(files[$0]) })
        table.selectRowIndexes(rows, byExtendingSelection: false)
        restoreScroll(mark)
        selectionChanged?()
    }

    func restoreScroll(_ mark: ShelfBookmark) {
        if let first = mark.first, let row = files.firstIndex(of: first) {
            let y = table.rect(ofRow: row).minY + mark.offset
            let target = contentView.constrainBoundsRect(CGRect(origin: NSPoint(x: 0, y: y), size: contentView.bounds.size))
            contentView.scroll(to: target.origin)
            reflectScrolledClipView(contentView)
        }
    }

    func updateFiles(_ next: [URL]) {
        guard files != next else { return }
        var mark = bookmark
        if next.first != files.first { mark.first = next.first; mark.offset = 0 }
        files = next
        table.reloadData()
        hasVerticalScroller = files.count > Self.maxVisibleRows
        restore(mark)
    }

    func selectAllFiles() { table.selectRowIndexes(IndexSet(files.indices), byExtendingSelection: false) }

    func numberOfRows(in tableView: NSTableView) -> Int { files.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard files.indices.contains(row) else { return nil }
        let id = NSUserInterfaceItemIdentifier("file-cell")
        let cell = tableView.makeView(withIdentifier: id, owner: self) as? FileShelfCell ?? FileShelfCell()
        cell.identifier = id
        cell.update(files[row])
        cell.setSelected(tableView.isRowSelected(row))
        return cell
    }

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> (any NSPasteboardWriting)? {
        guard files.indices.contains(row), files[row].isFileURL else { return nil }
        return files[row] as NSURL
    }

    func tableView(_ tableView: NSTableView, draggingSession session: NSDraggingSession,
                   willBeginAt screenPoint: NSPoint, forRowIndexes rowIndexes: IndexSet) {
        guard !isDraggingFiles else { return }
        isDraggingFiles = true
        session.animatesToStartingPositionsOnCancelOrFail = true
        session.draggingFormation = rowIndexes.count > 1 ? .stack : .none
        trace("files", "drag started count=\(rowIndexes.count)")
        dragChanged?(true)
    }

    func tableView(_ tableView: NSTableView, draggingSession session: NSDraggingSession,
                   endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        guard isDraggingFiles else { return }
        isDraggingFiles = false
        trace("files", "drag ended operation=\(operation.rawValue)")
        dragChanged?(false)
    }
}

private final class FileShelfTable: NSTableView {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private final class FileShelfCell: NSTableCellView {
    private let icon = NSImageView()
    private let name = label("", size: 12, weight: .medium)
    private let grip = NSImageView(image: symbol("line.3.horizontal", size: 10))

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.white.withAlphaComponent(0.07).cgColor
        layer?.cornerRadius = 8
        layer?.cornerCurve = .continuous
        icon.contentTintColor = NSColor.white.withAlphaComponent(0.82)
        icon.widthAnchor.constraint(equalToConstant: 20).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 20).isActive = true
        name.lineBreakMode = .byTruncatingMiddle
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        grip.contentTintColor = NSColor.white.withAlphaComponent(0.4)
        grip.widthAnchor.constraint(equalToConstant: 16).isActive = true
        pin(stack([icon, name, NSView(), grip], spacing: 8), vertical: 4, horizontal: 9)
        imageView = icon
        textField = name
    }

    required init?(coder: NSCoder) { nil }

    func setSelected(_ selected: Bool) {
        let contrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        layer?.backgroundColor = (selected ? NSColor(srgbRed: 0.05, green: 0.28, blue: 0.52, alpha: 1)
                                            : NSColor.white.withAlphaComponent(0.07)).cgColor
        layer?.borderColor = (contrast ? NSColor.white : NSColor.systemCyan).cgColor
        layer?.borderWidth = selected ? (contrast ? 2 : 1) : 0
        grip.image = symbol(selected ? "checkmark" : "line.3.horizontal", size: selected ? 12 : 10)
        grip.contentTintColor = .white.withAlphaComponent(selected ? 1 : 0.55)
    }

    func update(_ url: URL) {
        name.stringValue = url.lastPathComponent
        toolTip = url.lastPathComponent
        icon.image = symbol(url.hasDirectoryPath ? "folder.fill" : "doc.fill", size: 16)
        setAccessibilityLabel(url.lastPathComponent)
    }
}

private final class InboxCards: NSStackView, NSTableViewDataSource, NSTableViewDelegate {
    private static let rowHeight: CGFloat = 62
    static let rowPitch: CGFloat = 70
    private static let emptyHeight: CGFloat = 22
    private static let cellID = NSUserInterfaceItemIdentifier("notification-card")
    private let empty = label("Пока нет уведомлений", size: 12, muted: true)
    private let scroll = NSScrollView()
    private let table = NSTableView()
    private let openApplication: (URL) -> Void
    private var notices: [NotchNotification] = []
    private var incoming: Set<UUID> = []
    private var opening = false
    private var swipe = InboxSwipe()
    private weak var activeCard: NotificationRow?
    private var pendingVerticalDelta: CGFloat = 0
    var visibleRows = 7 { didSet { updateHeight() } }

    var dismissNotice: ((UUID) -> Void)?
    var requestAccess: (() -> Void)?
    var isHandlingGesture: Bool { swipe.isTracking && !swipe.isClosing }
    var hasNotices: Bool { !notices.isEmpty }
    var windowHeight: CGFloat { 56 + listHeight }
    private var listHeight: CGFloat {
        notices.isEmpty ? Self.emptyHeight : CGFloat(min(notices.count, visibleRows)) * Self.rowPitch
    }

    private lazy var scrollHeight = scroll.heightAnchor.constraint(equalToConstant: 0)

    init(openApplication: @escaping (URL) -> Void) {
        self.openApplication = openApplication
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .centerX
        addArrangedSubview(empty)
        let access = OverlayButton(title: "Разрешить доступ к уведомлениям…", target: self, action: #selector(accessSettings))
        access.controlSize = .small
        access.appearance = NSAppearance(named: .darkAqua)
        access.isHidden = true
        access.heightAnchor.constraint(equalToConstant: Self.emptyHeight).isActive = true
        accessButton = access
        addArrangedSubview(access)
        empty.heightAnchor.constraint(equalToConstant: Self.emptyHeight).isActive = true

        let column = NSTableColumn(identifier: Self.cellID)
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.headerView = nil
        table.backgroundColor = .clear
        table.style = .plain
        table.selectionHighlightStyle = .none
        table.rowHeight = Self.rowHeight
        table.intercellSpacing = CGSize(width: 0, height: Self.rowPitch - Self.rowHeight)
        table.dataSource = self
        table.delegate = self
        table.autoresizingMask = [.width]
        scroll.drawsBackground = false
        scroll.scrollerStyle = .overlay
        scroll.scrollerKnobStyle = .light
        scroll.autohidesScrollers = true
        scroll.horizontalScrollElasticity = .none
        scroll.documentView = table
        addArrangedSubview(scroll)
        scroll.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
        scrollHeight.isActive = true
        updateHeight()
    }

    required init?(coder: NSCoder) { nil }

    private weak var accessButton: NSButton?
    @objc private func accessSettings() { requestAccess?() }

    private func updateHeight() {
        let needsAccess = notices.isEmpty && !AXIsProcessTrusted()
        accessButton?.isHidden = !needsAccess
        empty.isHidden = !notices.isEmpty || needsAccess
        scroll.isHidden = notices.isEmpty
        scrollHeight.constant = notices.isEmpty ? 0 : listHeight
        scroll.hasVerticalScroller = notices.count > visibleRows
    }

    func update(_ next: [NotchNotification], opening: Bool) {
        if next.isEmpty {
            notices = []
            incoming.removeAll()
            updateHeight()
            table.reloadData()
            scroll.contentView.scroll(to: .zero)
            scroll.reflectScrolledClipView(scroll.contentView)
            return
        }
        self.opening = opening
        if opening {
            notices = next
            incoming = Set(next.prefix(visibleRows).map(\.id))
            updateHeight()
            table.reloadData()
            return
        }
        let oldIDs = Set(notices.map(\.id))
        let newIDs = Set(next.map(\.id))
        let removed = IndexSet(notices.indices.filter { !newIDs.contains(notices[$0].id) })
        let added = IndexSet(next.indices.filter { !oldIDs.contains(next[$0].id) })
        let oldTop = table.rows(in: table.visibleRect).location
        let scrollY = scroll.contentView.bounds.minY
        let anchor = scrollY > 1 && notices.indices.contains(oldTop) ? notices[oldTop].id : nil
        let offset = anchor == nil ? 0 : scrollY - table.rect(ofRow: oldTop).minY
        incoming = Set(added.map { next[$0].id })
        notices = next
        updateHeight()

        table.beginUpdates()
        if !removed.isEmpty { table.removeRows(at: removed, withAnimation: []) }
        if !added.isEmpty { table.insertRows(at: added, withAnimation: []) }
        table.endUpdates()
        if let anchor, let row = next.firstIndex(where: { $0.id == anchor }) {
            scroll.contentView.scroll(to: NSPoint(x: 0, y: table.rect(ofRow: row).minY + offset))
            scroll.reflectScrolledClipView(scroll.contentView)
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { notices.count }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let cell = tableView.makeView(withIdentifier: Self.cellID, owner: self) as? InboxCell ?? InboxCell()
        cell.identifier = Self.cellID
        guard notices.indices.contains(row) else { return nil }
        let notice = notices[row]
        cell.fill(with: notice) { [weak self] url in
            guard let self, !isHandlingGesture else { return }
            openApplication(url)
        }
        cell.remove = { [weak self] id in
            guard let self, !isHandlingGesture else { return }
            dismissNotice?(id)
        }
        if incoming.remove(notice.id) != nil && row < visibleRows {
            cell.card?.reveal(delay: opening ? 0.06 + Double(row) * 0.018 : 0)
        }
        return cell
    }

    func cancelSwipe() {
        activeCard?.settleSwipe()
        activeCard = nil
        swipe = InboxSwipe()
        pendingVerticalDelta = 0
    }

    func handleScroll(_ event: NSEvent, remove: ((UUID) -> Void)?, close: (() -> Void)?) -> Bool {
        guard event.hasPreciseScrollingDeltas else { return false }
        let deltaY = event.scrollingDeltaY
        if !event.momentumPhase.isEmpty {
            if !swipe.eatsMomentum { scrollVertically(by: deltaY) }
            return true
        }
        let phase = event.phase
        if phase.isEmpty {
            scrollVertically(by: deltaY)
            return true
        }
        if phase.contains(.mayBegin) {
            cancelSwipe()
            return true
        }
        if phase.contains(.began) || (phase.contains(.changed) && !swipe.isTracking) {
            cancelSwipe()
            let point = table.convert(event.locationInWindow, from: nil)
            if table.visibleRect.contains(point) {
                let row = table.row(at: point)
                let nearbyRow = row >= 0 ? row : table.row(at: NSPoint(x: point.x, y: point.y + 4))
                if nearbyRow >= 0, let cell = table.view(atColumn: 0, row: nearbyRow, makeIfNecessary: true) as? InboxCell,
                   cell.card?.isDismissing == false {
                    activeCard = cell.card
                    activeCard?.cancelClick()
                }
            }
        }
        let direction: CGFloat = event.isDirectionInvertedFromDevice ? -1 : 1
        let action = swipe.accept(phase: phase, x: -event.scrollingDeltaX * direction,
                                  up: deltaY * direction, at: event.timestamp,
                                  hasCard: activeCard != nil, canClose: notices.count <= visibleRows)
        if phase.contains(.began) || phase.contains(.ended) || phase.contains(.cancelled) {
            trace("gesture", "inbox swipe phase=\(phase.rawValue) action=\(action)")
        }
        switch action {
        case .pending:
            pendingVerticalDelta += deltaY
            return true
        case .scroll:
            if !phase.contains(.cancelled) { scrollVertically(by: pendingVerticalDelta + deltaY) }
            activeCard = nil
        case .drag(let distance):
            activeCard?.drag(to: distance)
        case .release(let distance):
            let card = activeCard
            activeCard = nil
            if let card, let remove {
                animateRemoval(of: card, toward: distance)
                remove(card.id)
            }
        case .reset:
            activeCard?.settleSwipe()
            activeCard = nil
        case .close:
            close?()
        case .consume:
            break
        }
        pendingVerticalDelta = 0
        return true
    }

    private func animateRemoval(of card: NotificationRow, toward distance: CGFloat) {
        guard let cell = card.superview as? InboxCell else { return }
        // Keep the slide visible while the table immediately fills the vacated row.
        let viewport = convert(scroll.contentView.bounds, from: scroll.contentView)
        let departure = InboxDeparture(frame: viewport)
        departure.clipsToBounds = true
        departure.autoresizingMask = isFlipped ? [.maxYMargin] : [.minYMargin]
        addSubview(departure, positioned: .above, relativeTo: scroll)
        let frame = departure.convert(card.bounds, from: card)
        cell.detachCard()
        card.translatesAutoresizingMaskIntoConstraints = true
        card.frame = frame
        departure.addSubview(card)
        let duration = card.dismiss(toward: distance)
        Task { @MainActor [weak departure] in
            try? await Task.sleep(for: .seconds(duration))
            departure?.removeFromSuperview()
        }
    }

    private func scrollVertically(by delta: CGFloat) {
        guard notices.count > visibleRows, delta.isFinite, delta != 0 else { return }
        // The window already owns the gesture. Apply its deltas without starting
        // a second scroll-wheel event monitor inside AppKit.
        let clip = scroll.contentView
        let offset = clip.isFlipped ? -delta : delta
        let target = clip.constrainBoundsRect(clip.bounds.offsetBy(dx: 0, dy: offset)).origin
        guard target != clip.bounds.origin else { return }
        clip.scroll(to: target)
        scroll.reflectScrolledClipView(clip)
    }
}

private final class InboxDeparture: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private final class InboxCell: NSTableCellView {
    private(set) var card: NotificationRow?
    var remove: ((UUID) -> Void)?
    private lazy var closeButton: OverlayButton = {
        let button = OverlayButton(image: symbol("xmark", size: 10), target: self, action: #selector(removeRow))
        button.isBordered = false
        button.contentTintColor = .white.withAlphaComponent(0.72)
        button.toolTip = "Убрать уведомление"
        button.translatesAutoresizingMaskIntoConstraints = false
        addSubview(button)
        NSLayoutConstraint.activate([
            button.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            button.centerYAnchor.constraint(equalTo: centerYAnchor),
            button.widthAnchor.constraint(equalToConstant: 28),
            button.heightAnchor.constraint(equalToConstant: 28)
        ])
        return button
    }()

    @objc private func removeRow() {
        guard let card, !card.isDismissing else { return }
        remove?(card.id)
    }

    func fill(with notice: NotchNotification, openApplication: @escaping (URL) -> Void) {
        if card?.id == notice.id { return }
        detachCard()
        let card = NotificationRow(notice, grouped: true, openApplication: openApplication)
        pin(card, horizontal: 1, below: closeButton)
        self.card = card
        closeButton.setAccessibilityLabel("Убрать уведомление «\(notice.title)»")
        closeButton.isHidden = false
    }

    func detachCard() {
        if card != nil { closeButton.isHidden = true }
        card?.removeFromSuperview()
        card = nil
    }
}

private final class NotificationRow: NSView {
    let id: UUID
    private(set) var isDismissing = false
    private let spokenText: String
    private var onClick: (() -> Void)?
    private var clickOrigin: NSPoint?

    init(_ notice: NotchNotification, grouped: Bool = false, openInbox: (() -> Void)? = nil,
         openApplication: @escaping (URL) -> Void) {
        id = notice.id
        spokenText = [notice.source, notice.title, notice.body].filter { !$0.isEmpty }.joined(separator: ", ")
        super.init(frame: .zero)
        wantsLayer = true
        if grouped {
            layer?.backgroundColor = NSColor(white: 1, alpha: 0.08).cgColor
            layer?.borderColor = NSColor(white: 1, alpha: 0.07).cgColor
            layer?.borderWidth = 1
            layer?.cornerRadius = 15
            layer?.cornerCurve = .continuous
        }
        let glyph = NSImageView(image: symbol(notice.symbol, size: 15))
        glyph.contentTintColor = NSColor(srgbRed: 0.80, green: 0.77, blue: 1, alpha: 1)
        let tile = NSView()
        tile.wantsLayer = true
        tile.layer?.backgroundColor = NSColor(srgbRed: 0.18, green: 0.15, blue: 0.32, alpha: 1).cgColor
        tile.layer?.cornerRadius = 9
        tile.widthAnchor.constraint(equalToConstant: 31).isActive = true
        tile.heightAnchor.constraint(equalToConstant: 31).isActive = true
        glyph.imageScaling = .scaleNone
        tile.pin(glyph)
        let isOwnNotification = Bundle.main.bundleIdentifier.map { $0 == notice.sender?.bundleID } ?? false
        if notice.sender == nil || isOwnNotification {
            setClickAction(openInbox, help: "Открыть список уведомлений")
        }
        if let sender = notice.sender {
            NotificationIcons.shared.load(for: sender) { [weak self, weak glyph, weak tile] application in
                if let application {
                    glyph?.image = application.icon
                    glyph?.imageScaling = .scaleProportionallyUpOrDown
                    glyph?.contentTintColor = nil
                    tile?.layer?.backgroundColor = nil
                    if !isOwnNotification {
                        self?.setClickAction({ openApplication(application.url) }, help: "Открыть приложение")
                    }
                } else {
                    self?.setClickAction(openInbox, help: "Открыть список уведомлений")
                }
            }
        }

        let title = label(notice.title, size: 13, weight: .semibold)
        var labels = [title]
        if !notice.source.isEmpty && notice.source != "Уведомление" {
            labels.insert(label(notice.source, size: 11, weight: .medium, muted: true), at: 0)
        }
        if !notice.body.isEmpty { labels.append(label(notice.body, size: 12, muted: true)) }
        let lines = NSStackView(views: labels)
        lines.orientation = .vertical
        lines.alignment = .leading
        lines.spacing = 2
        for line in labels {
            line.widthAnchor.constraint(equalTo: lines.widthAnchor).isActive = true
            line.toolTip = line.stringValue
        }
        tile.translatesAutoresizingMaskIntoConstraints = false
        lines.translatesAutoresizingMaskIntoConstraints = false
        addSubview(tile)
        addSubview(lines)
        let inset: CGFloat = grouped ? 10 : 18
        NSLayoutConstraint.activate([
            tile.leadingAnchor.constraint(equalTo: leadingAnchor, constant: inset),
            tile.centerYAnchor.constraint(equalTo: centerYAnchor),
            lines.leadingAnchor.constraint(equalTo: tile.trailingAnchor, constant: 10),
            lines.trailingAnchor.constraint(equalTo: trailingAnchor, constant: grouped ? -34 : -inset),
            lines.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    private func setClickAction(_ action: (() -> Void)?, help: String) {
        onClick = action
        setAccessibilityElement(action != nil)
        if action != nil {
            setAccessibilityRole(.button)
            setAccessibilityLabel(spokenText)
            setAccessibilityHelp(help)
        }
        window?.invalidateCursorRects(for: self)
    }

    override func resetCursorRects() {
        if onClick != nil && !isDismissing { addCursorRect(bounds, cursor: .pointingHand) }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit != nil && onClick != nil && !isDismissing ? self : hit
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { onClick != nil && !isDismissing }

    override func mouseDown(with event: NSEvent) {
        if onClick != nil && !isDismissing { clickOrigin = event.locationInWindow }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let origin = clickOrigin else { return }
        let current = event.locationInWindow
        if hypot(current.x - origin.x, current.y - origin.y) > 6 { cancelClick() }
    }

    override func mouseUp(with event: NSEvent) {
        defer { cancelClick() }
        guard clickOrigin != nil, visibleRect.contains(convert(event.locationInWindow, from: nil)) else { return }
        _ = accessibilityPerformPress()
    }

    override func accessibilityPerformPress() -> Bool {
        guard !isDismissing, let onClick else { return false }
        onClick()
        return true
    }

    func cancelClick() { clickOrigin = nil }

    func drag(to distance: CGFloat) {
        guard let layer, !isDismissing else { return }
        layer.removeAnimation(forKey: "cardSwipe")
        layer.removeAnimation(forKey: "cardReveal")
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.transform = CATransform3DMakeTranslation(distance, 0, 0)
        layer.opacity = Float(max(0.35, 1 - abs(distance) / max(1, bounds.width)))
        CATransaction.commit()
    }

    func settleSwipe() {
        guard !isDismissing, let layer, layer.transform.m41 != 0 else { return }
        animateSwipe(to: 0, opacity: 1, duration: 0.13)
    }

    func dismiss(toward distance: CGFloat) -> TimeInterval {
        cancelClick()
        isDismissing = true
        setAccessibilityElement(false)
        window?.invalidateCursorRects(for: self)
        let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let target = (distance < 0 ? -1.0 : 1.0) * (bounds.width + 16)
        let duration = reduced ? 0.10 : 0.15
        animateSwipe(to: reduced ? distance : target, opacity: 0, duration: duration)
        return duration
    }

    private func animateSwipe(to x: CGFloat, opacity: Float, duration: TimeInterval) {
        guard let layer else { return }
        let current = layer.presentation() ?? layer
        let slide = CABasicAnimation(keyPath: "transform.translation.x")
        slide.fromValue = current.transform.m41
        slide.toValue = x
        slide.duration = duration
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = current.opacity
        fade.toValue = opacity
        fade.duration = duration
        let motion = CAAnimationGroup()
        motion.animations = [slide, fade]
        motion.duration = duration
        motion.timingFunction = CAMediaTimingFunction(name: .easeOut)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.transform = CATransform3DMakeTranslation(x, 0, 0)
        layer.opacity = opacity
        layer.add(motion, forKey: "cardSwipe")
        CATransaction.commit()
    }

    func reveal(delay: TimeInterval) {
        guard let layer else { return }
        let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let duration = reduced ? 0.15 : 0.25
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.toValue = 1
        fade.duration = duration
        let slide = CABasicAnimation(keyPath: "transform.translation.y")
        slide.fromValue = reduced ? 0 : 7
        slide.toValue = 0
        slide.duration = duration
        let group = CAAnimationGroup()
        group.animations = [fade, slide]
        group.duration = duration
        group.beginTime = layer.convertTime(CACurrentMediaTime(), from: nil) + (reduced ? 0 : delay)
        group.fillMode = .backwards
        group.timingFunction = CAMediaTimingFunction(name: .easeOut)
        layer.add(group, forKey: "cardReveal")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }
}

@MainActor
private func symbol(_ name: String, size: CGFloat) -> NSImage {
    let image = NSImage(systemSymbolName: name, accessibilityDescription: nil) ?? NSImage(size: .zero)
    return image.withSymbolConfiguration(.init(pointSize: size, weight: .semibold)) ?? image
}

@MainActor
private func label(
    _ title: String, size: CGFloat, weight: NSFont.Weight = .regular, muted: Bool = false
) -> NSTextField {
    let label = NSTextField(labelWithString: title)
    label.font = .systemFont(ofSize: size, weight: weight)
    label.textColor = muted ? NSColor.white.withAlphaComponent(NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast ? 0.86 : 0.68) : .white
    label.lineBreakMode = .byTruncatingTail
    label.maximumNumberOfLines = 1
    return label
}

@MainActor
private func stack(_ views: [NSView], spacing: CGFloat) -> NSStackView {
    let stack = NSStackView(views: views)
    stack.orientation = .horizontal
    stack.alignment = .centerY
    stack.spacing = spacing
    return stack
}

private extension NSView {
    func pin(_ view: NSView, vertical: CGFloat = 0, horizontal: CGFloat = 0, below: NSView? = nil) {
        view.translatesAutoresizingMaskIntoConstraints = false
        addSubview(view, positioned: below == nil ? .above : .below, relativeTo: below)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: leadingAnchor, constant: horizontal),
            view.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -horizontal),
            view.topAnchor.constraint(equalTo: topAnchor, constant: vertical),
            view.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -vertical)
        ])
    }
}


@MainActor
func announce(_ message: String, in window: NSWindow?) {
    guard let window else { return }
    NSAccessibility.post(element: window, notification: .announcementRequested, userInfo: [
        .announcement: message, .priority: NSAccessibilityPriorityLevel.medium.rawValue
    ])
}
