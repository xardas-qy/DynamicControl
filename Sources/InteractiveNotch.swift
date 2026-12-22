import AppKit
import QuartzCore

struct NotchInteraction {
    enum Target { case notch, panel }
    private var targets: Set<Target> = []
    private var suppressHover = false
    private(set) var overNotch = false
    var receiving: Bool { !targets.isEmpty }
    var canOpenHover: Bool { overNotch && !receiving && !suppressHover }

    mutating func hover(_ inside: Bool, buttonDown: Bool) {
        overNotch = inside
        // A drag can generate tracking events even when the OS no longer
        // delivers draggingEntered. Only a fresh hover may open the inbox.
        suppressHover = inside && (buttonDown || receiving || suppressHover)
    }

    mutating func drag(_ inside: Bool, target: Target) {
        if inside {
            targets.insert(target)
            if target == .notch || overNotch { suppressHover = true }
        } else {
            targets.remove(target)
        }
    }
}

@MainActor
final class InteractiveNotch {
    private let target = NotchHitButton()
    private let dropView = FileDropView(frame: .zero)
    private let highlight = NSView()
    private let gradient = CAGradientLayer()
    private let expansion = CAShapeLayer()
    private let dropMark = CAShapeLayer()
    private let hitPanel = NotchHoverWindow()
    private let highlightPanel = NotchHoverWindow()
    private var hovering = false
    private var panelVisible = false
    private var draggingFiles = false
    private var notchSize = CGSize.zero
    private var notchFrame: CGRect?
    private var hoverFrame: CGRect?
    private var bandActive = false

    var hoverChanged: ((Bool) -> Void)?
    var openInbox: (() -> Void)?
    var receiveDrop: ((NSPasteboard) -> Bool)? {
        didSet { dropView.receiveDrop = receiveDrop }
    }
    var canAcceptFiles: (() -> Bool)? { didSet { dropView.canAcceptFiles = canAcceptFiles } }
    var dragHover: ((Bool) -> Void)?

    init() {
        target.isBordered = false
        target.title = ""
        target.setAccessibilityLabel("Открыть уведомления")
        target.target = self
        target.action = #selector(openNotifications)
        target.hoverChanged = { [weak self] inside in self?.setHovering(inside) }
        dropView.dragHover = { [weak self] inside in
            guard let self else { return }
            draggingFiles = inside
            dragHover?(inside)
            updateHighlight()
        }
        target.autoresizingMask = [.width, .height]
        target.frame = dropView.bounds
        dropView.addSubview(target)
        hitPanel.contentView = dropView
        // Keep the hit surface inside the notch even while the two blue edges expand beyond it.
        hitPanel.backgroundColor = NSColor.black.withAlphaComponent(0.01)
        highlightPanel.ignoresMouseEvents = true
        highlightPanel.contentView = highlight
        highlight.wantsLayer = true
        highlight.clipsToBounds = true
        gradient.anchorPoint = CGPoint(x: 0.5, y: 1)
        gradient.startPoint = CGPoint(x: 0, y: 0.5)
        gradient.endPoint = CGPoint(x: 1, y: 0.5)
        let edge = NSColor(srgbRed: 0.25, green: 0.60, blue: 1, alpha: 1)
        let rim = edge.withAlphaComponent(0.82)
        let spill = edge.withAlphaComponent(0.20)
        gradient.colors = [rim, spill, .clear, spill, rim].map(\.cgColor)
        gradient.locations = [0, 0.03, 0.5, 0.97, 1]
        gradient.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
        gradient.cornerRadius = 11
        gradient.cornerCurve = .continuous
        gradient.opacity = 0
        highlight.layer?.insertSublayer(gradient, at: 0)
        expansion.fillColor = NSColor.black.cgColor
        expansion.opacity = 0
        highlight.layer?.addSublayer(expansion)
        dropMark.strokeColor = NSColor.white.cgColor
        dropMark.lineCap = .round
        dropMark.lineWidth = 1.5
        dropMark.isHidden = true
        highlight.layer?.addSublayer(dropMark)
    }

    func reposition() {
        guard let screen = NSScreen.screens.first(where: { $0.safeAreaInsets.top > 0 }),
              let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea,
              right.minX > left.maxX else { trace("notch", "no notched screen"); close(); return }
        let depth = screen.safeAreaInsets.top
        let lip: CGFloat = 6
        let hit = CGRect(x: left.maxX, y: screen.frame.maxY - depth - lip,
                         width: right.minX - left.maxX, height: depth + lip)
        notchSize = CGSize(width: hit.width, height: depth)
        let frame = hit.insetBy(dx: -8, dy: 0)
        hoverFrame = frame
        if !bandActive { highlightPanel.setFrame(frame, display: false) }
        notchFrame = hit
        // The drag destination must never follow the animated shelf. Changing
        // its frame or level mid-drag can cause repeated AppKit exits/reentries.
        if hitPanel.frame != hit { hitPanel.setFrame(hit, display: false) }
        target.frame = dropView.bounds
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if !bandActive { gradient.position = CGPoint(x: frame.width / 2, y: hit.height) }
        CATransaction.commit()
        highlightPanel.orderFrontRegardless()
        hitPanel.orderFrontRegardless()
        trace("notch", "reposition hit=\(hitPanel.windowNumber) onActiveSpace=\(hitPanel.isOnActiveSpace) frame=\(hit)")
        setHovering(hit.contains(NSEvent.mouseLocation), immediate: true)
    }

    func activeSpaceChanged() {
        if hitPanel.isVisible, !hitPanel.isOnActiveSpace, !hitPanel.occlusionState.contains(.visible) {
            trace("notch", "rejoining active Space")
            hitPanel.orderOut(nil)
            highlightPanel.orderOut(nil)
            reposition()
        } else if bandActive, !highlightPanel.isOnActiveSpace, !highlightPanel.occlusionState.contains(.visible) {
            // This surface is decorative. Its visibility never determines whether input or the panel works.
            highlightPanel.orderOut(nil)
            highlightPanel.orderFrontRegardless()
            trace("notch", "expanded menu bar rejoined active Space")
        }
    }

    func close() {
        trace("notch", "close")
        dropView.resetDrop()
        setExpandedBand(nil)
        hitPanel.orderOut(nil)
        highlightPanel.orderOut(nil)
        setHovering(false, immediate: true)
    }

    @objc private func openNotifications() { openInbox?() }

    func setPanelVisible(_ visible: Bool) {
        guard panelVisible != visible else { return }
        panelVisible = visible
        updateHighlight()
    }

    func refreshHoverLocation() {
        setHovering(hitPanel.isVisible && notchFrame?.contains(NSEvent.mouseLocation) == true, immediate: true)
    }

    func setExpandedBand(_ band: IslandTopBand?) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        expansion.removeAllAnimations()
        if let band {
            let newlyExpanded = !bandActive
            bandActive = true
            gradient.removeAllAnimations()
            gradient.opacity = 0
            if highlightPanel.frame != band.frame { highlightPanel.setFrame(band.frame, display: false) }
            expansion.frame = CGRect(origin: .zero, size: band.frame.size)
            expansion.path = band.path
            expansion.opacity = band.opacityTo
            if !band.frames.isEmpty {
                let motion = CAKeyframeAnimation(keyPath: "path")
                motion.values = band.frames
                motion.duration = band.duration
                expansion.add(motion, forKey: "reveal")
            }
            if band.duration > 0, band.opacityFrom != band.opacityTo {
                let fade = CABasicAnimation(keyPath: "opacity")
                fade.fromValue = band.opacityFrom
                fade.toValue = band.opacityTo
                fade.duration = band.duration
                fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                expansion.add(fade, forKey: "fade")
            }
            if newlyExpanded, highlightPanel.isVisible, !highlightPanel.isOnActiveSpace,
               !highlightPanel.occlusionState.contains(.visible) {
                highlightPanel.orderOut(nil)
            }
            if !highlightPanel.isVisible { highlightPanel.orderFrontRegardless() }
        } else if bandActive {
            bandActive = false
            expansion.opacity = 0
            expansion.path = nil
            if let hoverFrame {
                highlightPanel.setFrame(hoverFrame, display: false)
                gradient.position = CGPoint(x: hoverFrame.width / 2, y: hoverFrame.height)
            }
        }
        CATransaction.commit()
        updateHighlight(immediate: true)
    }

    private func setHovering(_ inside: Bool, immediate: Bool = false) {
        guard immediate || hovering != inside else { return }
        let changed = inside != hovering
        hovering = inside
        updateHighlight(immediate: immediate)
        if changed { trace("notch", "hover=\(inside)") }
        if changed || immediate { hoverChanged?(inside) }
    }

    private func updateHighlight(immediate: Bool = false) {
        let inside = (draggingFiles || (hovering && NSEvent.pressedMouseButtons & 1 == 0)) && !panelVisible && !bandActive
        let previous = gradient.presentation() ?? gradient
        let oldBounds = previous.bounds
        let oldOpacity = previous.opacity
        let oldStops = previous.locations
        let newBounds = CGRect(origin: .zero, size: inside ? highlightPanel.frame.size : notchSize)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dropMark.isHidden = !draggingFiles
        if draggingFiles {
            // Decorate only the existing surface. Never move a drag destination.
            dropMark.frame = CGRect(origin: .zero, size: highlightPanel.frame.size)
            let path = CGMutablePath()
            let y = dropMark.bounds.midY
            let offset = notchSize.width / 2 + 4
            for x in [dropMark.bounds.midX - offset, dropMark.bounds.midX + offset] {
                path.move(to: CGPoint(x: x - 2.5, y: y))
                path.addLine(to: CGPoint(x: x + 2.5, y: y))
                path.move(to: CGPoint(x: x, y: y - 2.5))
                path.addLine(to: CGPoint(x: x, y: y + 2.5))
            }
            dropMark.path = path
        }
        gradient.removeAllAnimations()
        gradient.bounds = newBounds
        gradient.opacity = inside ? 1 : 0
        gradient.locations = inside ? [0, 0.32, 0.5, 0.68, 1] : [0, 0.03, 0.5, 0.97, 1]
        if !immediate && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let bounds = CABasicAnimation(keyPath: "bounds")
            bounds.fromValue = oldBounds
            bounds.toValue = newBounds
            let opacity = CABasicAnimation(keyPath: "opacity")
            opacity.fromValue = oldOpacity
            opacity.toValue = gradient.opacity
            let group = CAAnimationGroup()
            let fill = CABasicAnimation(keyPath: "locations")
            fill.fromValue = oldStops
            fill.toValue = gradient.locations
            group.animations = [bounds, opacity, fill]
            group.duration = inside ? 0.18 : 0.14
            fill.duration = group.duration
            bounds.duration = group.duration
            opacity.duration = group.duration
            group.timingFunction = CAMediaTimingFunction(name: .easeOut)
            gradient.add(group, forKey: "hover")
        }
        CATransaction.commit()
    }
}

private final class NotchHitButton: NSButton {
    var hoverChanged: ((Bool) -> Void)?
    private var hoverArea: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .mouseEnteredAndExited, .activeAlways],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        hoverArea = area
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseEntered(with event: NSEvent) { hoverChanged?(true) }
    override func mouseExited(with event: NSEvent) { hoverChanged?(false) }
    override func draw(_ dirtyRect: NSRect) {}
}

private final class NotchHoverWindow: NSPanel {
    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 2)
        collectionBehavior = [.canJoinAllSpaces, .canJoinAllApplications, .stationary, .ignoresCycle]
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        hidesOnDeactivate = false
        isMovable = false
        animationBehavior = .none
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}
