import AppKit
import CoreAudio
import IOKit.hidsystem
import IOKit.pwr_mgt

@main
struct StabilityChecks {
    static func main() {
        if CommandLine.arguments.contains("--file-drops") { checkFileDrops(); return }
        if CommandLine.arguments.contains("--display-awake") {
            checkSystemAssertion()
            return
        }
        displayAwakeLifecycle()
        var session = DesktopSession()
        session.receive(NSWorkspace.willSleepNotification)
        session.receive(DesktopSession.locked)
        session.receive(NSWorkspace.screensDidSleepNotification)
        session.receive(NSWorkspace.didWakeNotification)
        session.receive(NSWorkspace.screensDidWakeNotification)
        precondition(!session.canResume)
        session.receive(NSWorkspace.sessionDidResignActiveNotification)
        session.receive(DesktopSession.unlocked)
        precondition(!session.canResume)
        session.receive(NSWorkspace.sessionDidBecomeActiveNotification)
        precondition(session.canResume)
        precondition(NotchPanel.coordinate(.nan) == "?" && NotchPanel.coordinate(.infinity) == "?")
        precondition(NotchPanel.coordinate(.greatestFiniteMagnitude) == "?" && NotchPanel.coordinate(-30.8) == "-31")
        diagnosticLogging()
        try! logSafety()
        deviceCancellation()
        pointerLevels()
        scanStorm()
        blockedService()
        hudReplacementInput()
        keyboardLayoutSwitching()
        islandGeometry()
        notchDragInteraction()
        islandContentLayout()
        panelRecoveryBudget()
        fileTransfers()
        fileShelfDrag()
        shelfActionsAndPrivacy()
        notificationHistory()
        controlsAndGestures()
        indicatorPreferences()
        headphoneRoutes()
        playbackTimeline()
        print("All stability checks passed")
    }

    @MainActor
    private static func checkSystemAssertion() {
        let screen = DisplayAwake()
        guard screen.setEnabled(true), let id = screen.assertion else {
            fatalError("macOS did not grant the display assertion")
        }
        let properties = IOPMAssertionCopyProperties(id)?.takeRetainedValue() as? [String: Any]
        let released = screen.setEnabled(false)
        precondition(released && !screen.isEnabled)
        precondition(properties?[kIOPMAssertionTypeKey] as? String == kIOPMAssertionTypePreventUserIdleDisplaySleep)
        precondition(IOPMAssertionCopyProperties(id)?.takeRetainedValue() == nil)
        print("macOS granted and released PreventUserIdleDisplaySleep")
    }

    @MainActor
    private static func displayAwakeLifecycle() {
        var acquired = 0, released = 0
        let screen = DisplayAwake(acquire: { id in
            acquired += 1
            id = 42
            return acquired == 1 ? kIOReturnError : kIOReturnSuccess
        }, release: { id in
            precondition(id == 42)
            released += 1
            return released == 1 ? kIOReturnError : kIOReturnSuccess
        })
        precondition(!screen.isEnabled && screen.setEnabled(false))
        precondition(!screen.setEnabled(true) && !screen.isEnabled)
        precondition(screen.setEnabled(true) && screen.setEnabled(true) && acquired == 2)
        precondition(!screen.setEnabled(false) && screen.isEnabled)
        precondition(screen.setEnabled(false) && screen.setEnabled(false) && released == 2)
        precondition(!screen.isEnabled)
        print("Display assertion handles repeated toggles, denied creation and retry after release failure")
    }

    @MainActor
    private static func islandContentLayout() {
        // Exercise the real AppKit constraints, not just the mathematical mask.
        let chrome = NotchChrome(frame: CGRect(x: 0, y: 0, width: 360, height: 78))
        let content = NSView()
        content.translatesAutoresizingMaskIntoConstraints = false
        chrome.contentArea.addSubview(content)
        let width = content.widthAnchor.constraint(equalToConstant: 360)
        let height = content.heightAnchor.constraint(equalToConstant: 78)
        NSLayoutConstraint.activate([
            width, height,
            content.centerXAnchor.constraint(equalTo: chrome.contentArea.centerXAnchor),
            content.topAnchor.constraint(equalTo: chrome.contentArea.topAnchor)
        ])
        for size in [CGSize(width: 360, height: 78), CGSize(width: 180, height: 39),
                     CGSize(width: 166, height: 39), CGSize(width: 354, height: 154)] {
            chrome.frame.size = size
            width.constant = size.width
            height.constant = size.height
            chrome.layoutSubtreeIfNeeded()
            let expected = CGRect(origin: .zero, size: size)
            precondition(chrome.contentArea.frame == expected)
            precondition(content.frame == expected)
        }
        print("AppKit lays out all content below the notch, including after resizing and screen changes")
    }

    private static func notchDragInteraction() {
        var state = NotchInteraction()
        state.hover(true, buttonDown: false)
        precondition(state.canOpenHover)
        for _ in 0..<3 {
            state.drag(true, target: .notch)
            precondition(state.receiving && !state.canOpenHover)
            state.drag(false, target: .notch)
            state.hover(true, buttonDown: false)
            precondition(!state.receiving && !state.canOpenHover)
        }
        state.hover(false, buttonDown: false)
        state.hover(true, buttonDown: true)
        state.hover(true, buttonDown: false)
        precondition(!state.canOpenHover)
        state.hover(false, buttonDown: false)
        state.drag(true, target: .notch)
        state.drag(true, target: .panel)
        state.drag(false, target: .notch)
        precondition(state.receiving)
        state.drag(false, target: .panel)
        state.hover(true, buttonDown: false)
        precondition(!state.receiving && !state.canOpenHover)
        state.hover(false, buttonDown: false)
        state.hover(true, buttonDown: false)
        precondition(state.canOpenHover)
        print("Drag exits, late tracking and held mouse buttons cannot open the inbox")
    }

    private static func islandGeometry() {
        let notchWidth: CGFloat = 156
        let notchDepth: CGFloat = 28
        let anchor = CGPoint(x: 640, y: 804)
        for contentWidth: CGFloat in [108, 166, 180, 245, 330, 350, 354, 360] {
            let width = IslandSilhouette.expandedWidth(contentWidth: contentWidth, notchWidth: notchWidth)
            let canvas = CGSize(width: width, height: 78)
            let pose = IslandPose(width: width, height: canvas.height)
            let frame = IslandSilhouette.panelFrame(anchor: anchor, canvas: canvas)
            let bandFrame = IslandSilhouette.menuBarFrame(anchor: anchor, canvas: canvas, notchDepth: notchDepth)
            precondition(frame.maxY == 804 && frame.midX == 640 && frame.minY == 726)
            precondition(bandFrame.minY == frame.maxY && bandFrame.maxY == 832 && bandFrame.width == frame.width)
            let mask = IslandSilhouette.outline(pose: pose, in: canvas, notchDepth: notchDepth)
            precondition(mask.boundingBoxOfPath == CGRect(x: 0, y: 0, width: width, height: 106))
            let inside = width / 2 + (width - 10) / 2 - 1
            // Both sides of the physical notch are filled all the way through the seam.
            for x in [inside, width - inside] {
                for y: CGFloat in [77, 79, 92, 105] {
                    precondition(mask.contains(CGPoint(x: x, y: y)))
                }
            }
            let bandMask = IslandSilhouette.menuBarPath(mask, canvas: canvas)
            for x in [inside, width - inside] {
                for y: CGFloat in [1, 14, 27] {
                    precondition(bandMask.contains(CGPoint(x: x, y: y)))
                }
            }
            precondition(!mask.contains(CGPoint(x: 1, y: 78)))
            precondition(IslandSilhouette.visiblePose(path: mask, canvas: canvas) == pose)
            let collapsed = IslandPose(width: 14, height: -notchDepth / 2)
            let hidden = IslandSilhouette.outline(pose: collapsed, in: canvas, notchDepth: notchDepth)
            precondition(hidden.boundingBoxOfPath.minY > canvas.height)
            precondition(hidden.boundingBoxOfPath.width < notchWidth)
            precondition(IslandSilhouette.visiblePose(path: hidden, canvas: canvas) == collapsed)
            for step in 0...32 {
                let progress = CGFloat(step) / 32
                let intermediate = IslandPose.between(collapsed, pose, progress: progress, opening: true)
                let outline = IslandSilhouette.outline(pose: intermediate, in: canvas, notchDepth: notchDepth)
                precondition(abs(outline.boundingBoxOfPath.maxY - 106) < 0.001)
                precondition(outline.boundingBoxOfPath.width.isFinite && outline.boundingBoxOfPath.height > 0)
            }
        }
        let detached = CGSize(width: 108, height: 39)
        precondition(IslandSilhouette.expandedWidth(contentWidth: detached.width, notchWidth: nil) == detached.width)
        let frame = IslandSilhouette.panelFrame(anchor: anchor, canvas: detached)
        precondition(frame.maxY == 804 && frame.height == 39)
        let path = IslandSilhouette.outline(pose: IslandPose(width: 108, height: 39), in: detached, notchDepth: 0)
        precondition(path.boundingBoxOfPath == CGRect(origin: .zero, size: detached))
        print("A separate menu-bar silhouette joins the panel without extending its interactive window into the menu bar")
    }

    private static func panelRecoveryBudget() {
        var panel = PanelVisibility()
        precondition(panel.check(ordered: true, visible: false, onActiveSpace: false, now: 0, afterGrace: false) == .replace)
        precondition(panel.check(ordered: true, visible: false, onActiveSpace: true, now: 0.18, afterGrace: false) == .wait)
        precondition(panel.check(ordered: true, visible: false, onActiveSpace: true, now: 0.53, afterGrace: true) == .fail)
        precondition(panel.check(ordered: true, visible: true, onActiveSpace: true, now: 1.18, afterGrace: false) == .confirmed)
        precondition(panel.check(ordered: true, visible: false, onActiveSpace: true, now: 1.5, afterGrace: false) == .wait)
        precondition(panel.check(ordered: true, visible: false, onActiveSpace: true, now: 1.85, afterGrace: true) == .covered)
        precondition(panel.check(ordered: true, visible: false, onActiveSpace: true, now: 2.6, afterGrace: true) == .fail)
        precondition(panel.check(ordered: true, visible: true, onActiveSpace: true, now: 3, afterGrace: true) == .confirmed)
        precondition(panel.check(ordered: false, visible: true, onActiveSpace: true, now: 4, afterGrace: false) == .fail)
        var recovery = PanelRecoveryBudget()
        precondition(recovery.take(now: 0))
        for i in 1...1000 {
            precondition(!recovery.take(now: Double(i) / 1000))
        }
        precondition(recovery.take(now: 2))
        precondition(!recovery.take(now: 2.1))
        precondition(recovery.take(now: 4))
        print("Window replacement is limited during bursts of visibility failures")
    }

    @MainActor
    private static func keyboardLayoutSwitching() {
        var tap = FnTap()
        precondition(!tap.release(at: 0, modifiersHeld: false))
        tap.press(at: 1, modifiersHeld: false)
        precondition(tap.release(at: 1.08, modifiersHeld: false))
        tap.press(at: 2, modifiersHeld: false)
        precondition(!tap.release(at: 2.6, modifiersHeld: false))
        tap.press(at: 3, modifiersHeld: false)
        tap.otherKeyActivity(at: 3.03)
        precondition(!tap.release(at: 3.08, modifiersHeld: false))
        tap.press(at: 4, modifiersHeld: true)
        precondition(!tap.release(at: 4.08, modifiersHeld: false))
        tap.press(at: 5, modifiersHeld: false)
        precondition(!tap.release(at: 5.08, modifiersHeld: true))
        // A late HID event for typing after the Fn release must not cancel the tap.
        tap.press(at: 6, modifiersHeld: false)
        tap.otherKeyActivity(at: 6.1)
        precondition(tap.release(at: 6.08, modifiersHeld: false))
        tap.press(at: 7, modifiersHeld: false)
        tap.otherKeyActivity(at: 6.99)
        precondition(tap.release(at: 7.08, modifiersHeld: false))

        let en = KeyboardLayout(id: "abc", abbreviation: "EN")
        let ru = KeyboardLayout(id: "russian", abbreviation: "RU")
        precondition(KeyboardLayout.next(after: en.id, in: [en, ru]) == ru)
        precondition(KeyboardLayout.next(after: ru.id, in: [en, ru]) == en)
        precondition(KeyboardLayout.next(after: en.id, in: [en]) == nil)
        precondition(KeyboardLayout.next(after: "unknown", in: [en, ru]) == nil)

        var activity = NotchActivity()
        activity.openInbox()
        let change = KeyboardLayoutChange(previous: en, selected: ru)
        let reverse = KeyboardLayoutChange(previous: ru, selected: en)
        let hud = KeyboardLayoutView(change, animated: true)
        hud.frame = NSRect(x: 0, y: 0, width: hud.panelWidth - 2 * KeyboardLayoutView.inset, height: 25)
        hud.layoutSubtreeIfNeeded()
        let row = hud.subviews.first as! NSStackView
        let left = row.arrangedSubviews[1], right = row.arrangedSubviews[3]
        let distance = right.frame.midX - left.frame.midX
        precondition(hud.panelWidth == 166 && distance > 0 && left.frame.midY == right.frame.midY)
        for index in 0..<20 {
            let swap = index.isMultiple(of: 2) ? reverse : change
            hud.update(swap, animated: true)
            precondition(hud.panelWidth == 166 && hud.accessibilityLabel() == "Раскладка \(swap.selected.abbreviation)")
            for (slot, start) in [(left, distance), (right, -distance)] {
                let group = slot.layer?.animation(forKey: "layoutSwap") as? CAAnimationGroup
                let move = group?.animations?.first as? CABasicAnimation
                precondition(move?.keyPath == "transform.translation.x")
                precondition((move?.fromValue as? NSNumber)?.doubleValue == start)
                precondition((move?.toValue as? NSNumber)?.doubleValue == 0)
            }
        }
        hud.update(reverse, animated: false)
        precondition(left.layer?.animation(forKey: "layoutSwap") == nil && right.layer?.animation(forKey: "layoutSwap") == nil)
        let third = KeyboardLayout(id: "third", abbreviation: "РУС")
        hud.update(KeyboardLayoutChange(previous: en, selected: third), animated: false)
        precondition(hud.panelWidth >= 166 && hud.accessibilityLabel() == "Раскладка РУС")
        activity.receive(.keyboardLayout(change), now: 1)
        precondition(activity.presentation(now: 1).0 == .keyboardLayout(change))
        precondition(!NotchPresentation.keyboardLayout(change).isMediaHUD)
        precondition(activity.keepVisible(until: 3))
        precondition(activity.presentation(now: 2.5).0 == .keyboardLayout(change))
        precondition(activity.presentation(now: 4).0 == .inbox([]))
        activity.receive(.keyboardLayout(change), now: 5)
        let level = VolumeOutput.speaker.indicator(level: 0.5, muted: false)
        activity.receive(.level(level), now: 5.1)
        precondition(activity.presentation(now: 5.1).0 == .level(level))
        precondition(activity.presentation(now: 8).0 == .inbox([]))
        print("Fn taps, chord cancellation, layout cycling and temporary notch presentation passed")
    }

    private static func diagnosticLogging() {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = DiagnosticLog(directory: directory)
        first.start()
        first.record("test", "first action")
        let finished = DispatchSemaphore(value: 0)
        first.flush { finished.signal() }
        precondition(finished.wait(timeout: .now() + 2) == .success)
        let second = DiagnosticLog(directory: directory)
        second.start()
        second.record("test", "second action")
        DispatchQueue.concurrentPerform(iterations: 500) { index in
            second.record("parallel", "event \(index)")
        }
        second.flush { finished.signal() }
        precondition(finished.wait(timeout: .now() + 2) == .success)
        let files = try! FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        precondition(files.count == 1)
        let log = try! String(contentsOf: files[0], encoding: .utf8)
        precondition(log.contains("[test] first action") && log.contains("[test] second action"))
        precondition(log.components(separatedBy: "[parallel]").count == 501)
        print("Diagnostic log preserves sessions and all 500 concurrent non-key records")
    }

    private static func logSafety() throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: folder) }
        let sentinel = folder.appendingPathComponent("DisplayControl-0000-notes.log")
        let data = Data("private".utf8)
        try data.write(to: sentinel)
        let nested = folder.appendingPathComponent("DisplayControl-2000-01-01-0000.log")
        try fm.createDirectory(at: nested, withIntermediateDirectories: false)
        try data.write(to: nested.appendingPathComponent("keep"))
        for index in 0..<26 {
            try Data().write(to: folder.appendingPathComponent(String(format: "DisplayControl-2001-01-01-%04d.log", index)))
        }
        let day = ISO8601DateFormatter().string(from: Date()).prefix(10)
        let prefix = "DisplayControl-\(day)-"
        let huge = folder.appendingPathComponent(prefix + "\(Int.max).log")
        try data.write(to: huge)
        try fm.createSymbolicLink(at: folder.appendingPathComponent(prefix + "0000.log"), withDestinationURL: sentinel)
        try fm.linkItem(at: sentinel, to: folder.appendingPathComponent(prefix + "0001.log"))
        let pipe = folder.appendingPathComponent(prefix + "0002.log")
        precondition(mkfifo(pipe.path, 0o600) == 0)
        let log = DiagnosticLog(directory: folder)
        let done = DispatchSemaphore(value: 0)
        log.start()
        log.record("test", "row\nno fake line")
        log.flush { done.signal() }
        precondition(done.wait(timeout: .now() + 3) == .success)
        let names = try fm.contentsOfDirectory(atPath: folder.path)
        precondition(names.filter { $0.hasPrefix("DisplayControl-2001-") }.count == 23)
        let generated = folder.appendingPathComponent(prefix + "0003.log")
        let result = try String(contentsOf: generated, encoding: .utf8)
        precondition(result.contains("row no fake line"))
        let oldData = try Data(contentsOf: huge)
        let preserved = try Data(contentsOf: nested.appendingPathComponent("keep"))
        precondition(oldData == data && preserved == data)
        let swipe = folder.appendingPathComponent("Swipe.log")
        try fm.createSymbolicLink(at: swipe, withDestinationURL: sentinel)
        log.writeSwipeReport("report") { success in precondition(success); done.signal() }
        precondition(done.wait(timeout: .now() + 3) == .success)
        let original = try Data(contentsOf: sentinel)
        let report = try String(contentsOf: swipe, encoding: .utf8)
        precondition(original == data && report == "report")
        for file in [swipe, generated] {
            let mode = try fm.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber
            precondition(mode?.intValue == 0o600)
        }
        try Data(repeating: 0, count: 4 * 1024 * 1024).write(to: generated)
        let next = DiagnosticLog(directory: folder)
        next.start()
        next.record("test", "rotate")
        next.flush { done.signal() }
        precondition(done.wait(timeout: .now() + 3) == .success)
        precondition(fm.fileExists(atPath: folder.appendingPathComponent(prefix + "0004.log").path))
        print("Log rotation, permissions, symlink, hard link, FIFO, directory and integer overflow cases passed")
    }

    @MainActor
    private static func pointerLevels() {
        let bounds = CGRect(x: 0, y: 0, width: 106, height: 24)
        func target(_ x: CGFloat, _ y: CGFloat = 12, _ style: IndicatorStyle = .bar, _ previous: Float? = nil) -> Float? {
            LevelBar.target(at: CGPoint(x: x, y: y), in: bounds, style: style, previous: previous)
        }
        precondition(target(-50) == 0 && target(53) == 0.5 && target(200) == 1)
        precondition(target(.nan) == nil && target(53, 12, .ring) == nil)
        precondition(target(63, 12, .ring) == 0.25 && target(43, 12, .ring) == 0.75)
        precondition(target(53, 2, .ring) == 0.5 && target(53, 22, .ring) == 0)
        precondition(target(54, 22, .ring, 0.98) == 1 && target(52, 22, .ring, 0.02) == 0)
        precondition(LevelBar.target(at: CGPoint(x: 52, y: 22), in: bounds, style: .ring, previous: nil) == 0)
        precondition(LevelBar.target(at: CGPoint(x: 53, y: 22), in: bounds, style: .ring, previous: nil, current: 0.9) == 1)
        precondition(LevelAdjustment.absolute(0.42).target(from: 0.9) == 0.42)
        precondition(LevelAdjustment.step(0.1).target(from: 0.95) == 1)
        let buffer = HUDCommandBuffer()
        buffer.setAudio(volume: true, mute: true)
        buffer.setBrightness(true)
        let audio = buffer.revision(for: .volume)!
        let display = buffer.revision(for: .brightness)!
        for i in 0...1000 {
            precondition(buffer.submit(.set(.volume, Float(i) / 1000), now: UInt64(i), revision: audio) == .accepted)
        }
        precondition(buffer.submit(.mute, now: 1001) == .accepted)
        precondition(buffer.submit(.set(.volume, 0.1), now: 1002, revision: audio) == .accepted)
        precondition(buffer.submit(.set(.brightness, 0.3), now: 1003, revision: display) == .accepted)
        precondition(buffer.take()?.action == .set(.volume, 1))
        precondition(buffer.take()?.action == .mute)
        precondition(buffer.take()?.action == .set(.volume, 0.1))
        precondition(buffer.take()?.action == .set(.brightness, 0.3) && buffer.take() == nil)
        precondition(buffer.submit(.set(.brightness, .nan), now: 1004, revision: display) == .unsupported)
        precondition(buffer.submit(.set(.volume, 0.8), now: 1005, revision: audio) == .accepted)
        buffer.setAudio(volume: false, mute: false)
        buffer.setAudio(volume: true, mute: true)
        precondition(buffer.take() == nil && buffer.submit(.set(.volume, 0.9), now: 1006, revision: audio) == .unsupported)
        buffer.setBrightness(false)
        buffer.setBrightness(true)
        precondition(buffer.submit(.set(.brightness, 1), now: 1007, revision: display) == .unsupported)
        var activity = NotchActivity()
        var level = DisplayBrightness.indicator(0.3)
        level.source = .menu
        activity.receive(.level(level), now: 0)
        precondition(activity.presentation(now: 2).0 == .level(level))
        activity.holdLevel(until: 5)
        precondition(activity.presentation(now: 4).0 == .level(level) && activity.presentation(now: 6).0 == nil)
        if CommandLine.arguments.contains("--appkit-events") {
            let slider = LevelBar()
            slider.frame = bounds
            var received: [Float] = []
            slider.beginAdjustment = { { received.append($0); return true } }
            func mouse(_ type: NSEvent.EventType, _ x: CGFloat) -> NSEvent {
                NSEvent.mouseEvent(with: type, location: CGPoint(x: x, y: 12), modifierFlags: [],
                                   timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0,
                                   clickCount: 1, pressure: 1)!
            }
            slider.mouseUp(with: mouse(.leftMouseUp, 3))
            slider.mouseDown(with: mouse(.leftMouseDown, 53))
            slider.mouseDragged(with: mouse(.leftMouseDragged, 103))
            slider.mouseUp(with: mouse(.leftMouseUp, 103))
            precondition(received == [0.5, 1] && !slider.isAdjusting)
            slider.mouseDown(with: mouse(.leftMouseDown, 3))
            slider.cancelAdjustment()
            slider.mouseDragged(with: mouse(.leftMouseDragged, 103))
            slider.mouseUp(with: mouse(.leftMouseUp, 103))
            precondition(received == [0.5, 1, 0])
        }
        print("Pointer and ring levels, menu lifetime, coalescing, key order and stale drag rejection passed")
    }

    private static func deviceCancellation() {
        let buffer = HUDCommandBuffer()
        let key = HUDKeyAction.volume(1 / 16)
        buffer.setAudio(volume: true, mute: true)
        buffer.setBrightness(true)
        precondition(!buffer.canWrite(key, now: 1))
        precondition(buffer.submit(key, now: 2) == .accepted)
        precondition(buffer.take() != nil && buffer.canWrite(key, now: 3))
        precondition(!buffer.canWrite(key, now: 2 + HUDCommandBuffer.maxDelay))
        let oldAudio = buffer.audioRevision
        let oldDisplay = buffer.displayRevision
        buffer.setAudio(volume: false, mute: false)
        buffer.setAudio(volume: true, mute: true, ifCurrent: oldAudio)
        precondition(!buffer.canWrite(key, now: 4))
        precondition(buffer.submit(.mute, now: 4) == .unsupported)
        buffer.setBrightness(false)
        buffer.setBrightness(true, ifCurrent: oldDisplay)
        precondition(buffer.submit(.brightness(0.1), now: 5) == .unsupported)
        precondition(!buffer.stopIfOverdue(now: 6, completing: true))
        buffer.setBrightness(true, ifCurrent: buffer.displayRevision)
        precondition(buffer.beginWork(since: 8))
        precondition(buffer.canWrite(.brightness(0.1), now: 9))
        buffer.stop()
        precondition(!buffer.canWrite(.brightness(0.1), now: 10))
        precondition(!NotchPresentation.controls.isMediaHUD && !NotchPresentation.inbox([]).isMediaHUD)
        precondition(NotchPresentation.level(DisplayBrightness.indicator(0.5)).isMediaHUD)
        let stalled = HUDCommandBuffer()
        precondition(stalled.beginWork(since: 8))
        precondition(stalled.stopIfOverdue(now: 8 + HUDCommandBuffer.maxDelay, completing: true))
        precondition(!stalled.stopIfOverdue(now: 9 + HUDCommandBuffer.maxDelay))
        print("Stopped, expired and invalidated device work rejected, media HUD isolated from other panels")
    }

    private static func controlsAndGestures() {
        var activity = NotchActivity()
        activity.openControls()
        precondition(activity.presentation(now: 0).0 == .controls)
        activity.endHover()
        precondition(activity.presentation(now: 0).0 == .controls)
        activity.dismiss()
        activity.beginHover(playing: false)
        precondition(activity.isHoverOpen && activity.presentation(now: 0).0 == .inbox([]))
        activity.endHover()
        precondition(!activity.hasOpenPanel)
        activity.beginHover(playing: true)
        precondition(activity.isHoverOpen && activity.presentation(now: 0).0 == .controls)
        activity.openInbox()
        activity.endHover()
        precondition(!activity.isHoverOpen && activity.presentation(now: 0).0 == .inbox([]))
        activity.openControls()
        let first = NotchNotification(source: "A", symbol: "bell", title: "Same", body: "")
        let second = NotchNotification(source: "A", symbol: "bell", title: "Same", body: "")
        activity.receive(.notification(first), now: 0)
        activity.receive(.notification(second), now: 0)
        precondition(activity.presentation(now: 0).0 == .notification(second))
        activity.openInbox()
        activity.removeNotice(first.id)
        precondition(activity.presentation(now: 1).0 == .inbox([second]))
        var swipe = InboxSwipe()
        for direction: CGFloat in [-1, 1] {
            precondition(swipe.accept(phase: .began, x: 0, up: 0, at: 1, hasCard: true, canClose: false) == .pending)
            precondition(swipe.accept(phase: .changed, x: direction * 3, up: 2, at: 1.01, hasCard: true, canClose: false) == .pending)
            precondition(swipe.accept(phase: .changed, x: direction * 5, up: 2, at: 1.02, hasCard: true, canClose: false) == .drag(direction * 8))
            precondition(swipe.accept(phase: .changed, x: direction * 12, up: 1, at: 1.03, hasCard: true, canClose: false) == .drag(direction * 20))
            precondition(swipe.accept(phase: .ended, x: 0, up: 0, at: 1.05, hasCard: true, canClose: false) == .release(direction * 20))
            precondition(swipe.eatsMomentum && !swipe.isTracking)
            precondition(swipe.accept(phase: .began, x: direction * 13, up: 1, at: 1.06, hasCard: true, canClose: false) == .drag(direction * 13))
            precondition(swipe.accept(phase: .ended, x: 0, up: 0, at: 1.10, hasCard: true, canClose: false) == .release(direction * 13))
        }
        precondition(swipe.accept(phase: .began, x: 12, up: 0, at: 2, hasCard: true, canClose: false) == .drag(12))
        precondition(swipe.accept(phase: .changed, x: 8, up: 0, at: 2.013, hasCard: true, canClose: false) == .drag(20))
        precondition(swipe.accept(phase: .ended, x: 0, up: 0, at: 2.3, hasCard: true, canClose: false) == .reset)
        precondition(swipe.accept(phase: .changed, x: -12, up: 0, at: 3, hasCard: true, canClose: false) == .drag(-12))
        precondition(swipe.accept(phase: .ended, x: -27, up: 0, at: 3.2, hasCard: true, canClose: false) == .release(-39))
        precondition(swipe.accept(phase: .began, x: 15, up: 15, at: 4, hasCard: true, canClose: false) == .scroll)
        precondition(swipe.accept(phase: .changed, x: 45, up: 6, at: 4.05, hasCard: true, canClose: false) == .scroll)
        precondition(swipe.accept(phase: .ended, x: 0, up: 0, at: 4.1, hasCard: true, canClose: false) == .scroll)
        precondition(!swipe.eatsMomentum && !swipe.isTracking)
        precondition(swipe.accept(phase: .began, x: 12, up: 1, at: 5, hasCard: true, canClose: false) == .drag(12))
        precondition(swipe.accept(phase: .cancelled, x: 0, up: 0, at: 5.2, hasCard: true, canClose: false) == .reset)
        precondition(swipe.accept(phase: .began, x: 1, up: 42, at: 6, hasCard: true, canClose: true) == .close)
        precondition(swipe.accept(phase: .began, x: 20, up: 0, at: 7, hasCard: true, canClose: false) == .drag(20))
        precondition(swipe.accept(phase: .changed, x: -5, up: 0, at: 7.01, hasCard: true, canClose: false) == .drag(15))
        precondition(swipe.accept(phase: .ended, x: 0, up: 0, at: 7.02, hasCard: true, canClose: false) == .reset)
    }

    private static func indicatorPreferences() {
        let suite = "DisplayControl.appearance-tests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("glass", forKey: "PanelTheme")
        defaults.set(false, forKey: "ShowVolumeNumber")
        defaults.set(true, forKey: "ShowBrightnessNumber")
        var appearance = PanelAppearance(defaults: defaults)
        precondition(!appearance.showsNumber(for: .volume) && appearance.showsNumber(for: .brightness))
        appearance.showVolumeNumber = true
        appearance.showBrightnessNumber = false
        appearance.indicatorStyle = .ring
        appearance.save(to: defaults)
        let restored = PanelAppearance(defaults: defaults)
        precondition(restored.showsNumber(for: .volume) && !restored.showsNumber(for: .brightness))
        precondition(restored.indicatorStyle == .ring)
    }

    private static func headphoneRoutes() {
        precondition(VolumeOutput.identify(source: 0x6864706e, terminals: []) == .headphones)
        precondition(VolumeOutput.identify(source: nil, terminals: [kAudioStreamTerminalTypeHeadphones]) == .headphones)
        precondition(VolumeOutput.identify(source: nil, terminals: [], name: "AirPods Pro") == .headphones)
        precondition(VolumeOutput.identify(source: nil, terminals: [], name: "Bluetooth Speaker") == .speaker)
        precondition(VolumeOutput.identify(source: nil, terminals: [kAudioStreamTerminalTypeHDMI]) == .speaker)

        var activity = NotchActivity()
        activity.receive(.volumeOutput(.headphones), now: 0)
        precondition(activity.presentation(now: 0).0 == nil)
        let speaker = VolumeOutput.speaker.indicator(level: 0.4, muted: true)
        activity.receive(.level(speaker), now: 1)
        let expiry = activity.presentation(now: 1).expires
        activity.receive(.volumeOutput(.headphones), now: 1.1)
        let updated = activity.presentation(now: 1.1)
        precondition(updated.0 == .level(VolumeOutput.headphones.indicator(level: 0.4, muted: true)))
        precondition(updated.expires == expiry)
        activity.receive(.volumeOutput(.speaker), now: 1.2)
        precondition(activity.presentation(now: 1.2).0 == .level(speaker))

        let brightness = LevelIndicator(control: .brightness, title: "Яркость", symbol: "sun.max.fill", value: 0.5)
        activity.receive(.level(brightness), now: 2)
        activity.receive(.volumeOutput(.headphones), now: 2.1)
        precondition(activity.presentation(now: 2.1).0 == .level(brightness))
    }

    private static func playbackTimeline() {
        precondition(PlaybackTimeline(duration: 0, position: 0, measuredAt: 0) == nil)
        precondition(PlaybackTimeline(duration: .infinity, position: 20, measuredAt: 0) == nil)
        precondition(PlaybackTimeline(duration: 180, position: .nan, measuredAt: 0) == nil)
        precondition(PlaybackTimeline(duration: 100, position: 0, measuredAt: .nan) == nil)
        let timing = PlaybackTimeline(duration: 180, position: 35, measuredAt: 100)!
        precondition(timing.position(at: 99, playing: true) == 35)
        precondition(timing.position(at: 105, playing: true) == 40)
        precondition(timing.position(at: 105, playing: false) == 35)
        precondition(timing.position(at: 999, playing: true) == 180)
    }

    private static func scanStorm() {
        var transient = BannerScanSchedule()
        transient.request(retry: true, probe: false)
        precondition(!transient.begin())
        transient.complete(now: 1, succeeded: false)
        precondition(transient.pending && transient.earliest == 1.35)
        precondition(!transient.begin())
        transient.complete(now: 2, succeeded: false)
        precondition(!transient.pending && transient.earliest == 6)
        var schedule = BannerScanSchedule()
        for _ in 0..<100_000 { schedule.request(retry: true, probe: true) }
        precondition(schedule.pending && schedule.begin())
        schedule.complete(now: 1, succeeded: true)
        precondition(schedule.pending && schedule.earliest > 1.2 && schedule.begin())
        schedule.complete(now: 2, succeeded: false)
        precondition(!schedule.pending && schedule.earliest == 2.35)
        schedule.request(retry: false, probe: false)
        precondition(!schedule.begin() && !schedule.pending && schedule.earliest == 2.35)
        schedule.complete(now: 4, succeeded: false)
        precondition(schedule.earliest == 8)
        schedule.complete(now: 8, succeeded: true)
        precondition(schedule.earliest < 9)
        print("100000 AX signals coalesced into two scans, timeout cooldown preserved")
    }

    private static func fileTransfers() {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try! FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let partial = folder.appendingPathComponent("Example.zip.crdownload")
        let done = folder.appendingPathComponent("Ready.txt")
        try! Data(repeating: 0, count: 32).write(to: partial)
        try! Data().write(to: done)
        let future = folder.appendingPathComponent("invalid.part")
        try! Data().write(to: future)
        try! FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(3600)], ofItemAtPath: future.path)
        try! FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("alias.part"), withDestinationURL: done)
        let downloads = DownloadWatcher.scan(folder)!
        precondition(downloads.count == 1 && downloads[0].name == "Example.zip" && downloads[0].bytes == 32)
        precondition(downloads[0].url.resolvingSymlinksInPath() == partial.resolvingSymlinksInPath())
        let watcherReady = DispatchSemaphore(value: 0)
        let watcherUpdates = DispatchSemaphore(value: 0)
        let watcher = DownloadWatcher(folder: folder) { update in
            if let first = update?.first, first.bytes == 32 { watcherReady.signal() }
            if let first = update?.first, first.bytes == 64 { watcherUpdates.signal() }
        }
        watcher.start()
        precondition(watcherReady.wait(timeout: .now() + 3) == .success)
        try! Data(repeating: 0, count: 64).write(to: partial)
        precondition(watcherUpdates.wait(timeout: .now() + 3) == .success)
        watcher.stop()

        var activity = NotchActivity()
        activity.setDownloads(downloads, now: 10)
        precondition(activity.presentation(now: 11).0 == .transfers(activity.transfers))
        precondition(activity.presentation(now: 14).0 == nil)
        activity.beginHover(playing: false)
        precondition(activity.presentation(now: 14).0 == .transfers(activity.transfers))
        activity.stageFiles([done, done, URL(string: "https://example.com")!])
        precondition(activity.transfers.files == [done.standardizedFileURL])
        activity.openTransfers()
        activity.clearFiles()
        activity.setDownloads([], now: 15)
        precondition(activity.presentation(now: 15).0 == .transfers(TransferState(monitoring: .watching)))
        print("Downloads update from disk, expire from the notch, and coexist with staged local files")
    }

    @MainActor
    private static func fileShelfDrag() {
        let files = (0..<8).map { URL(fileURLWithPath: "/tmp/DisplayControl-shelf-\($0).txt") }
        var activity = NotchActivity()
        precondition(activity.presentation(now: 0).0 == nil)
        activity.stageFiles(files + [files[0], URL(string: "https://example.com")!])
        precondition(activity.transfers.files == files.map(\.standardizedFileURL))
        activity.beginHover(playing: true)
        precondition(activity.isHoverOpen && activity.presentation(now: 0).0 == .transfers(activity.transfers))
        activity.beginFileDrag()
        activity.endHover()
        let level = VolumeOutput.speaker.indicator(level: 0.5, muted: false)
        activity.receive(.level(level), now: 1)
        precondition(activity.presentation(now: 1.1).0 == .transfers(activity.transfers))
        activity.endFileDrag()
        activity.endHover()
        precondition(activity.presentation(now: 5).0 == nil && activity.transfers.files.count == files.count)
        activity.showStagedFiles()
        precondition(activity.isHoverOpen && activity.presentation(now: 5).0 == .transfers(activity.transfers))
        activity.openTransfers()
        activity.receive(.level(level), now: 5)
        activity.showStagedFiles()
        precondition(!activity.isHoverOpen && activity.presentation(now: 5).0 == .transfers(activity.transfers))

        let shelf = FileShelfView()
        shelf.updateFiles(activity.transfers.files)
        guard let table = shelf.documentView as? NSTableView else {
            preconditionFailure("Expected native file shelf table")
        }
        precondition(shelf.numberOfRows(in: table) == files.count)
        precondition(shelf.visibleHeight == 136 && shelf.hasVerticalScroller)
        shelf.frame = CGRect(x: 0, y: 0, width: 314, height: shelf.visibleHeight)
        shelf.layoutSubtreeIfNeeded()
        let firstCell = shelf.tableView(table, viewFor: table.tableColumns.first, row: 0) as? NSTableCellView
        precondition(firstCell?.textField?.stringValue == files[0].lastPathComponent)
        for (row, url) in files.enumerated() {
            let writer = shelf.tableView(table, pasteboardWriterForRow: row) as? NSURL
            precondition(writer as URL? == url.standardizedFileURL)
        }
        precondition(shelf.tableView(table, pasteboardWriterForRow: -1) == nil)
        precondition(shelf.tableView(table, pasteboardWriterForRow: files.count) == nil)
        shelf.selectAllFiles()
        precondition(table.selectedRowIndexes.count == files.count)
        shelf.updateFiles([files[3]])
        precondition(shelf.visibleHeight == 34 && !shelf.hasVerticalScroller)
        precondition(table.selectedRowIndexes == IndexSet(integer: 0))
        shelf.updateFiles([])
        precondition(shelf.visibleHeight == 0 && table.selectedRowIndexes.isEmpty)
        activity.clearFiles()
        precondition(activity.transfers.files.isEmpty)
        print("File shelf takes priority over music, retains files after drag, and exports native file URLs")
    }

    @MainActor
    private static func shelfActionsAndPrivacy() {
        let files = (0...20).map { URL(fileURLWithPath: "/tmp/DisplayControl-\($0).pdf").standardizedFileURL }
        var activity = NotchActivity()
        activity.stageFiles(Array(files.prefix(19)))
        activity.stageFiles(Array(files.suffix(2)))
        precondition(activity.transfers.feedback == "Добавлено 1 из 2")
        let full = [files[19]] + Array(files.prefix(19))
        activity.stageFiles([files[20]])
        precondition(activity.transfers.files == full && activity.transfers.available == 0)
        activity.stageFiles([full[0]])
        precondition(activity.transfers.feedback == "Уже на полке")
        activity.fileFeedback(nil)
        let view = TransferView()
        view.update(activity.transfers)
        let table = view.shelf.documentView as! NSTableView
        var sent: [[URL]] = []
        view.share = { sent.append($0); return true }
        view.shareFiles()
        precondition(sent.isEmpty)
        table.selectRowIndexes([2], byExtendingSelection: false)
        view.shareFiles()
        table.selectRowIndexes([1, 16], byExtendingSelection: false)
        view.shareFiles()
        let selected = [full[1], full[16]]
        let mark = view.shelf.bookmark
        view.shelf.selectAllFiles()
        view.shareFiles()
        precondition(sent == [[full[2]], selected, full])
        var failed = false
        view.share = { _ in false }
        view.shareUnavailable = { failed = true }
        view.shareFiles()
        precondition(failed)
        let restored = TransferView()
        restored.update(TransferState(files: Array(full.reversed())))
        restored.shelf.restore(mark)
        precondition(restored.shelf.selectedFiles == Array(selected.reversed()))
        restored.removeFiles = { activity.removeFiles($0) }
        restored.discardFiles()
        precondition(activity.transfers.files == full.filter { !selected.contains($0) })
        restored.update(activity.transfers)
        restored.shelf.restore(mark)
        precondition(restored.shelf.selectedFiles.isEmpty)
        let original = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let data = Data("original".utf8)
        try! data.write(to: original)
        defer { try? FileManager.default.removeItem(at: original) }
        activity.stageFiles([original])
        activity.removeFiles([original.standardizedFileURL])
        activity.clearFiles()
        precondition((try? Data(contentsOf: original)) == data)

        activity.privatePreviews = true
        activity.beginHover(playing: true)
        let notice = NotchNotification(source: "Test", symbol: "bell", title: "Hidden", body: "Private")
        activity.receive(.notification(notice), now: 2)
        let preview = activity.presentation(now: 3)
        precondition(preview.0 == .summary(notices: 1, files: 0, downloads: 0) && preview.expires == 6)
        precondition(activity.presentation(now: 6).0 == .controls && !activity.wantsKeyboard)
        activity.endHover()
        activity.stageFiles([files[0]])
        activity.beginHover(playing: true)
        precondition(activity.presentation(now: 7).0 == .summary(notices: 1, files: 1, downloads: 0))
        activity.openTransfers()
        precondition(activity.wantsKeyboard && activity.presentation(now: 8).0 == .transfers(activity.transfers))
        activity.receive(.notification(notice), now: 9)
        precondition(activity.presentation(now: 10).0 == .summary(notices: 2, files: 1, downloads: 0))
        precondition(activity.presentation(now: 13).0 == .transfers(activity.transfers))
        activity.openInbox()
        precondition(activity.wantsKeyboard && activity.presentation(now: 14).0 == .inbox([notice, notice]))
        print("AirDrop selection (0/1/2/20), shelf capacity, restoration, originals and private previews passed")
    }

    private static func blockedService() {
        let banner = ServiceRunLoop(name: "Test stalled AX service")
        let input = ServiceRunLoop(name: "Test input service")
        let entered = DispatchSemaphore(value: 0), resume = DispatchSemaphore(value: 0)
        let heartbeat = DispatchSemaphore(value: 0), finished = DispatchSemaphore(value: 0)
        banner.perform {
            entered.signal()
            _ = resume.wait(timeout: .now() + 2)
        }
        precondition(entered.wait(timeout: .now() + 1) == .success)
        let start = ProcessInfo.processInfo.systemUptime
        for _ in 0..<1000 { input.perform { heartbeat.signal() } }
        for _ in 0..<1000 { precondition(heartbeat.wait(timeout: .now() + 0.5) == .success) }
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        input.finish { finished.signal() }
        banner.finish { finished.signal() }
        resume.signal()
        for _ in 0..<2 { precondition(finished.wait(timeout: .now() + 1) == .success) }
        let late = DispatchSemaphore(value: 0)
        banner.perform { late.signal() }
        precondition(late.wait(timeout: .now() + 0.02) == .timedOut)
        print(String(format: "1000 input callbacks during a stalled AX request in %.1f ms", elapsed * 1000))
    }

    private static func event(_ code: Int32, _ phase: Int32, repeatKey: Bool = false,
                              flags: NSEvent.ModifierFlags = []) -> HUDKeyAction.Key? {
        let data = Int(code) << 16 | Int(phase) << 8 | (repeatKey ? 1 : 0)
        // The native round trip needs an interactive AppKit session on some systems.
        if CommandLine.arguments.contains("--appkit-events") {
            guard let cg = NSEvent.otherEvent(with: .systemDefined, location: .zero, modifierFlags: flags, timestamp: 0,
                windowNumber: 0, context: nil, subtype: Int16(NX_SUBTYPE_AUX_CONTROL_BUTTONS),
                data1: data, data2: -1)?.cgEvent else { preconditionFailure() }
            return HUDKeyAction.Key(cg)
        }
        return HUDKeyAction.Key(data1: data, flags: flags)
    }

    private static func hudReplacementInput() {
        let fineDown = event(NX_KEYTYPE_SOUND_DOWN, NX_KEYDOWN, repeatKey: true, flags: [.option, .shift])
        precondition(fineDown?.action == .volume(-1 / 64))
        precondition(fineDown?.isRepeat == true)
        precondition(event(NX_KEYTYPE_SOUND_UP, NX_KEYDOWN, flags: .option) == nil)
        precondition(event(NX_KEYTYPE_SOUND_DOWN, NX_KEYDOWN, flags: .command) == nil)
        precondition(event(NX_KEYTYPE_MUTE, NX_KEYDOWN, flags: .control) == nil)
        precondition(event(NX_KEYTYPE_PLAY, NX_KEYDOWN) == nil)
        precondition(event(NX_KEYTYPE_MUTE, 0) == nil)
        precondition(event(NX_KEYTYPE_BRIGHTNESS_UP, NX_KEYUP)?.isDown == false)

        let buffer = HUDCommandBuffer()
        buffer.setAudio(volume: true, mute: false)
        buffer.setBrightness(true)
        precondition(buffer.submit(.mute, now: 0) == .unsupported)
        for index in 0..<8 {
            precondition(buffer.submit(.volume(Float(index)), now: UInt64(index)) == .accepted)
        }
        precondition(buffer.submit(.brightness(1 / 16), now: 8) == .queueFull)
        precondition(buffer.take()?.action == .volume(0))
        precondition(buffer.submit(.brightness(1 / 16), now: HUDCommandBuffer.maxDelay) == .deviceBusy)
        precondition(!buffer.stopIfOverdue(now: 9, completing: true))
        for index in 1..<8 {
            precondition(buffer.take()?.action == .volume(Float(index)))
            precondition(!buffer.stopIfOverdue(now: 9, completing: true))
        }
        precondition(buffer.submit(.brightness(1 / 16), now: HUDCommandBuffer.maxDelay) == .accepted)
        buffer.setAudio(volume: false, mute: false)
        precondition(buffer.submit(.volume(1 / 16), now: HUDCommandBuffer.maxDelay) == .unsupported)
        precondition(buffer.take()?.action == .brightness(1 / 16))
        precondition(!buffer.stopIfOverdue(now: HUDCommandBuffer.maxDelay + 1, completing: true))
        precondition(!buffer.stopIfOverdue(now: 2 * HUDCommandBuffer.maxDelay))

        let brightnessWrite = HUDCommandBuffer.maxDelay + 1
        precondition(buffer.beginWork(since: brightnessWrite))
        precondition(buffer.submit(.brightness(1 / 16), now: brightnessWrite) == .accepted)
        precondition(buffer.submit(.brightness(1 / 16), now: brightnessWrite + HUDCommandBuffer.maxDelay) == .deviceBusy)
        precondition(!buffer.stopIfOverdue(now: brightnessWrite + HUDCommandBuffer.maxDelay - 1))
        precondition(buffer.stopIfOverdue(now: brightnessWrite + HUDCommandBuffer.maxDelay))
        precondition(buffer.take() == nil && buffer.submit(.brightness(1 / 16), now: brightnessWrite) == .stopped)
        precondition(!buffer.beginWork(since: brightnessWrite + 1))
        print("The media filter bounds repeat bursts, passes through unsupported output and stops after a stalled device")
    }

    private static func notificationHistory() {
        if CommandLine.arguments.contains("--appkit-events") {
            let plain = CGEvent(keyboardEventSource: nil, virtualKey: 97, keyDown: true)!
            precondition(HUDKeyAction.Key(plain) == nil)
        }
        precondition(SystemBannerText.parse(["Низкий уровень заряда"])?.id == "battery:low")
        precondition(SystemBannerText.parse(["Закрыть"]) == nil)
        precondition(SystemBannerText.parse(["Unknown banner", "Вкл."]) == nil)
        precondition(NotificationBannerText.parse(["title": "Смена", "header": "TIME SENSITIVE"])?.source == "Срочное уведомление")
        precondition(NotificationBannerText.parse(["title": "Смена", "header": "TIME SENSITIVE",
                                                   "appname": "Календарь"])?.source == "Календарь")
        precondition(NotificationBannerText.parse(["title": "Сообщение"])?.source == "")
        let calendar = NotificationBannerText.parse(["title": "Смена", "header": "TIME SENSITIVE", "bundleid": "com.apple.iCal"])
        precondition(calendar?.sender == NotificationSender(bundleID: "com.apple.iCal", name: nil))
        let telegram = NotificationBannerText.parse(["title": "Сообщение", "appicon": "Telegram"])
        precondition(telegram?.sender == NotificationSender(bundleID: nil, name: "Telegram"))
        let alert = NotificationBannerText.parse(["title": "Напоминание", "header": "Time Sensitive"],
                                                 cardIdentifier: "banner:com.apple.reminders/123")
        precondition(alert?.sender?.bundleID == "com.apple.reminders")
        precondition(NotificationBannerText.parse(["title": "Mail", "body": "Telegram"])?.sender == nil)
        let bannerID = "9F221C3A-2894-4B12-9FD6-396B9AA929C9"
        let nativeTelegram = NotificationBannerText.parse(
            ["title": "Чат, группа", "body": "Привет, как дела?"],
            cardIdentifier: bannerID,
            accessibilityDescription: "Telegram, Чат, группа, Привет, как дела?, с\u{00A0}iPhone"
        )
        precondition(nativeTelegram?.sender == NotificationSender(bundleID: nil, name: "Telegram"))
        precondition(nativeTelegram?.source == "Telegram" && nativeTelegram?.title == "Чат, группа")
        let nativeCalendar = NotificationBannerText.parse(
            ["title": "Смена", "body": "Сегодня в 17:00", "header": "TIME SENSITIVE"],
            cardIdentifier: bannerID, stackingIdentifier: "bundleIdentifier:com.apple.iCal",
            accessibilityDescription: "Календарь, TIME SENSITIVE, Смена, Сегодня в 17:00"
        )
        precondition(nativeCalendar?.sender == NotificationSender(bundleID: "com.apple.iCal", name: "Календарь"))
        precondition(NotificationBannerText.parse(["title": "Mail", "body": "Telegram"], cardIdentifier: bannerID,
                                                  accessibilityDescription: "Mail, Telegram")?.sender == nil)
        precondition(NotificationBannerText.field(for: "App-Bundle-Identifier", isImage: false) == "bundleid")
        precondition(NotificationBannerText.field(for: "icon", isImage: false) == nil)
        var activity = NotchActivity()
        for i in 0..<10_000 {
            let notice = NotificationBannerText.parse(["title": String(i), "body": "body"])!
            activity.receive(.notification(notice), now: Double(i))
        }
        activity.openInbox()
        guard case .inbox(let notices) = activity.presentation(now: 10_000).0 else { preconditionFailure() }
        precondition(notices.count == 10_000 && notices.first?.title == "9999" && notices.last?.title == "0")
        let level = LevelIndicator(control: .volume, title: "", symbol: "", value: 0.5)
        activity.receive(.level(level), now: 10_000)
        precondition(activity.presentation(now: 10_000).0 == .level(level))
        precondition(activity.presentation(now: 11_000).0 == .inbox(notices))
        activity.clearNotices()
        precondition(activity.presentation(now: 11_000).0 == .inbox([]))
        activity.dismiss()
        activity.receive(.notification(notices[0]), now: 11_001)
        activity.clearNotices()
        precondition(activity.presentation(now: 11_001).0 == nil)
        activity.openInbox()
        activity.receive(.notification(notices[1]), now: 11_002)
        precondition(activity.presentation(now: 11_002).0 == .inbox([notices[1]]))
        activity.receive(.notification(notices[2]), now: 11_003)
        precondition(activity.presentation(now: 11_003).0 == .inbox([notices[2], notices[1]]))
        activity.removeNotice(notices[2].id)
        precondition(activity.presentation(now: 11_004).0 == .inbox([notices[1]]))
        print("Low battery, media expiry and complete session history verified")
    }
}

@MainActor
private final class ShelfDragInfo: NSObject, NSDraggingInfo {
    let draggingPasteboard: NSPasteboard
    init(_ board: NSPasteboard) { draggingPasteboard = board }
    var draggingSourceOperationMask: NSDragOperation = .copy
    var draggingSource: Any?
    var draggingDestinationWindow: NSWindow? { nil }
    var draggingLocation: NSPoint { .zero }
    var draggedImageLocation: NSPoint { .zero }
    nonisolated var draggedImage: NSImage? { nil }
    var draggingSequenceNumber = 1
    var draggingFormation: NSDraggingFormation = .none
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 0
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    func slideDraggedImage(to screenPoint: NSPoint) {}
    func resetSpringLoading() {}
    func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions, for view: NSView?,
                                classes: [AnyClass], searchOptions: [NSPasteboard.ReadingOptionKey: Any] = [:],
                                using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
}

private final class ShelfPromise: NSObject, NSFilePromiseProviderDelegate {
    func filePromiseProvider(_ provider: NSFilePromiseProvider, fileNameForType type: String) -> String { "attachment.txt" }
    nonisolated func filePromiseProvider(_ provider: NSFilePromiseProvider, writePromiseTo url: URL,
                                         completionHandler: @escaping ((any Error)?) -> Void) {
        do {
            try Data("attachment".utf8).write(to: url)
            completionHandler(nil)
        } catch { completionHandler(error) }
    }
}

extension StabilityChecks {
    @MainActor
    static func checkFileDrops() {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        var activity = NotchActivity()
        var deliveries = 0
        func drainCallbacks() {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        let receiver = FileShelfReceiver()
        receiver.deliver = { urls, _ in
            deliveries += 1
            activity.stageFiles(urls)
            activity.showStagedFiles()
        }
        let drag = ShelfDragInfo(board)
        let notch = FileDropView(frame: .zero)
        let panel = HoverViewport(frame: .zero)
        for target in [notch, panel] {
            target.receiveDrop = receiver.accept
            precondition(target.registeredDraggedTypes.contains(.fileURL))
        }
        let files = ["Чёлка 1.txt", "a #2.pdf"].map { URL(fileURLWithPath: "/tmp/" + $0) }
        precondition(board.writeObjects(files as [NSURL]))
        precondition(notch.draggingEntered(drag) == .copy)
        precondition(notch.draggingUpdated(drag) == .copy && notch.prepareForDragOperation(drag))
        precondition(notch.performDragOperation(drag))
        precondition(deliveries == 0 && !activity.hasOpenPanel)
        board.clearContents()
        drainCallbacks()
        precondition(deliveries == 1)
        precondition(activity.transfers.files == files.map(\.standardizedFileURL))
        activity.endHover()
        activity.beginHover(playing: true)
        precondition(activity.presentation(now: 0).0 == .transfers(activity.transfers))
        let shelf = FileShelfView()
        shelf.updateFiles(activity.transfers.files)
        let table = shelf.documentView as! NSTableView
        let exported = files.indices.compactMap { shelf.tableView(table, pasteboardWriterForRow: $0) }
        board.clearContents()
        precondition(board.writeObjects(exported))
        precondition(DroppedFiles.read(board) == activity.transfers.files)
        notch.canAcceptFiles = { false }
        precondition(notch.draggingEntered(drag).isEmpty && !notch.prepareForDragOperation(drag))
        notch.draggingExited(drag)
        notch.canAcceptFiles = nil
        let batch = (0..<23).map { URL(fileURLWithPath: "/tmp/drop-\($0).txt") }
        board.clearContents()
        precondition(board.writeObjects(batch as [NSURL]))
        let result = DroppedFiles.batch(board)
        precondition(result.urls.count == TransferState.capacity && result.offered == batch.count)
        board.clearContents()
        precondition(board.writeObjects(exported))
        print("Native URL drop, full shelf rejection, batch count, hover and drag-out round trip passed")
        var hoverChanges: [Bool] = []
        notch.dragHover = { hoverChanges.append($0) }
        drag.draggingSequenceNumber = 46
        drag.draggingSourceOperationMask = .every
        for _ in 0..<3 {
            precondition(notch.draggingEntered(drag) == .copy)
            notch.draggingExited(drag)
        }
        precondition(hoverChanges == [true, false, true, false, true, false])
        precondition(!notch.performDragOperation(drag))
        for target in [notch, panel] {
            precondition(target.draggingEntered(drag) == .copy)
            target.receiveDrop = nil
            precondition(target.registeredDraggedTypes.isEmpty && !target.performDragOperation(drag))
            target.receiveDrop = receiver.accept
            precondition(target.registeredDraggedTypes.contains(.fileURL))
        }
        drainCallbacks()
        precondition(deliveries == 1)
        print("Repeated exits and disabling both destinations leave no pending drop")
        drag.draggingSequenceNumber = 2
        drag.draggingSourceOperationMask = .every
        precondition(notch.draggingEntered(drag) == .copy)
        drag.draggingSourceOperationMask = []
        precondition(notch.prepareForDragOperation(drag) && notch.performDragOperation(drag))
        precondition(!notch.performDragOperation(drag))
        receiver.reset()
        drainCallbacks()
        precondition(deliveries == 1)
        drag.draggingSequenceNumber = 3
        drag.draggingSourceOperationMask = .every
        precondition(notch.draggingEntered(drag) == .copy)
        notch.draggingExited(drag)
        precondition(!notch.prepareForDragOperation(drag) && !notch.performDragOperation(drag))
        drag.draggingSequenceNumber = 4
        precondition(panel.draggingEntered(drag) == .copy)
        drag.draggingSequenceNumber = 3
        panel.draggingEnded(drag)
        precondition(!panel.performDragOperation(drag))
        drag.draggingSequenceNumber = 4
        precondition(panel.draggingUpdated(drag) == .copy)
        drag.draggingSourceOperationMask = .move
        precondition(panel.draggingUpdated(drag).isEmpty)
        precondition(!panel.prepareForDragOperation(drag) && !panel.performDragOperation(drag))
        drainCallbacks()
        precondition(deliveries == 1)
        print("Deferred delivery, reset, cancellations, stale callbacks and operation changes passed")
        board.clearContents()
        precondition(board.setPropertyList(["/tmp/legacy file.txt"], forType: DroppedFiles.filenames))
        drag.draggingSourceOperationMask = .generic
        precondition(panel.draggingEntered(drag) == .generic && panel.performDragOperation(drag))
        precondition(deliveries == 1)
        drainCallbacks()
        precondition(deliveries == 2 && activity.transfers.files.first?.lastPathComponent == "legacy file.txt")
        drag.draggingSourceOperationMask = .move
        precondition(panel.draggingEntered(drag).isEmpty && !panel.performDragOperation(drag))
        board.clearContents()
        drag.draggingSourceOperationMask = .copy
        precondition(board.writeObjects([URL(string: "https://example.com")! as NSURL]))
        precondition(panel.draggingEntered(drag).isEmpty && !panel.performDragOperation(drag))
        print("Legacy file lists accepted, move-only sources and web links rejected")
        board.clearContents()
        let delegate = ShelfPromise()
        let promise = NSFilePromiseProvider(fileType: "public.plain-text", delegate: delegate)
        withExtendedLifetime(delegate) {
            precondition(board.writeObjects([promise]))
            precondition(panel.draggingEntered(drag) == .copy && panel.prepareForDragOperation(drag))
            precondition(DroppedFiles.read(board).isEmpty)
            let receivers = board.readObjects(forClasses: [NSFilePromiseReceiver.self])
            precondition(receivers?.count == 1 && receivers?.first is NSFilePromiseReceiver)
            panel.draggingExited(drag)
            print("Promised attachment recognized before drop")
        }
    }
}
