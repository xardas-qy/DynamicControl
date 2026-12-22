import AppKit
import QuartzCore

@MainActor
final class NotchControls: NSStackView {
    private let cover = NSImageView()
    private let signal = TrackWaveform()
    private let coverTile = NSView()
    private let title = NSTextField(labelWithString: "")
    private let artist = NSTextField(labelWithString: "")
    private let transport = NSStackView()
    private let elapsed = NSTextField(labelWithString: "")
    private let duration = NSTextField(labelWithString: "")
    private let timeline = NSStackView()
    private let scrubber = PlaybackSlider()
    private lazy var access = OverlayButton(title: "Открыть настройки…", target: self, action: #selector(openAutomation))
    private var header: NSStackView?
    private var track: MusicTrack?
    private var scrubTrack: MusicTrack?
    private var pendingSeek: (position: TimeInterval, requestedAt: TimeInterval)?
    private var missingRelease = false
    private var nextSync: TimeInterval = 0
    private var clock: Timer?
    private var toggle: NSButton?
    var command: ((MusicCommand) -> Void)?
    var seek: ((TimeInterval, MusicTrack) -> Bool)?
    var scrubbingEnded: (() -> Void)?
    var isScrubbing: Bool { scrubber.isScrubbing }
    var syncPosition: (() -> Void)?

    var panelHeight: CGFloat {
        let lines = ceil(title.intrinsicContentSize.height + artist.intrinsicContentSize.height) + 2
        return 24 + max(46, lines) + (transport.isHidden ? 0 : 38) + (timeline.isHidden ? 0 : 30) + (access.isHidden ? 0 : 36)
    }

    init() {
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .centerX
        spacing = 8
        title.font = .systemFont(ofSize: 16, weight: .semibold)
        title.textColor = .white
        artist.font = .systemFont(ofSize: 12, weight: .medium)
        artist.textColor = .white.withAlphaComponent(0.65)
        for label in [title, artist] {
            label.lineBreakMode = .byTruncatingTail
            label.maximumNumberOfLines = 1
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        let labels = NSStackView(views: [title, artist])
        labels.orientation = .vertical
        labels.alignment = .leading
        labels.spacing = 2
        cover.imageScaling = .scaleProportionallyUpOrDown
        cover.contentTintColor = .white.withAlphaComponent(0.65)
        coverTile.wantsLayer = true
        coverTile.layer?.cornerRadius = 11
        coverTile.layer?.cornerCurve = .continuous
        coverTile.layer?.masksToBounds = true
        coverTile.layer?.backgroundColor = NSColor(white: 0.13, alpha: 1).cgColor
        cover.frame = NSRect(x: 0, y: 0, width: 46, height: 46)
        cover.autoresizingMask = [.width, .height]
        coverTile.frame.size = cover.frame.size
        coverTile.addSubview(cover)
        let header = NSStackView(views: [coverTile, labels, NSView(), signal])
        self.header = header
        header.spacing = 12
        addArrangedSubview(header)
        NSLayoutConstraint.activate([coverTile.widthAnchor.constraint(equalToConstant: 46),
                                     coverTile.heightAnchor.constraint(equalToConstant: 46),
                                     signal.widthAnchor.constraint(equalToConstant: 24),
                                     signal.heightAnchor.constraint(equalToConstant: 22),
                                     header.widthAnchor.constraint(equalTo: widthAnchor)])
        scrubber.minValue = 0
        scrubber.maxValue = 1
        scrubber.isContinuous = true
        scrubber.target = self
        scrubber.action = #selector(scrubberChanged)
        scrubber.setAccessibilityLabel("Позиция в треке")
        scrubber.onStart = { [weak self] in
            guard let self else { return }
            missingRelease = false
            scrubTrack = track
        }
        scrubber.onEnd = { [weak self] in self?.finishScrubbing() }
        timeline.orientation = .horizontal
        timeline.alignment = .centerY
        timeline.spacing = 8
        timeline.appearance = NSAppearance(named: .darkAqua)
        for label in [elapsed, duration] {
            label.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
            label.textColor = .white.withAlphaComponent(0.66)
            label.setContentCompressionResistancePriority(.required, for: .horizontal)
            label.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        }
        scrubber.setContentHuggingPriority(.defaultLow, for: .horizontal)
        scrubber.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        duration.alignment = .right
        timeline.addArrangedSubview(elapsed)
        timeline.addArrangedSubview(scrubber)
        timeline.addArrangedSubview(duration)
        addArrangedSubview(timeline)
        NSLayoutConstraint.activate([timeline.heightAnchor.constraint(equalToConstant: 22),
                                     timeline.widthAnchor.constraint(equalTo: widthAnchor),
                                     elapsed.widthAnchor.constraint(greaterThanOrEqualToConstant: 30),
                                     duration.widthAnchor.constraint(greaterThanOrEqualToConstant: 30)])
        timeline.isHidden = true
        transport.spacing = 14
        for (i, glyph) in ["backward.fill", "play.fill", "forward.fill"].enumerated() {
            let button = OverlayButton(image: NSImage(systemSymbolName: glyph, accessibilityDescription: nil) ?? NSImage(),
                                  target: self, action: #selector(transportClick(_:)))
            button.isBordered = false
            button.wantsLayer = true
            button.contentTintColor = .white
            button.tag = i
            button.setAccessibilityLabel(["Предыдущий трек", "Воспроизвести или приостановить", "Следующий трек"][i])
            button.symbolConfiguration = .init(pointSize: i == 1 ? 22 : 17, weight: .semibold)
            button.widthAnchor.constraint(equalToConstant: 40).isActive = true
            button.heightAnchor.constraint(equalToConstant: 30).isActive = true
            transport.addArrangedSubview(button)
            if i == 1 { toggle = button }
        }
        addArrangedSubview(transport)
        access.toolTip = "Разреши DisplayControl управлять плеером в разделе «Автоматизация»"
        access.setAccessibilityHelp(access.toolTip)
        access.appearance = NSAppearance(named: .darkAqua)
        access.heightAnchor.constraint(equalToConstant: 28).isActive = true
        access.isHidden = true
        addArrangedSubview(access)

    }

    required init?(coder: NSCoder) { nil }

    @objc private func openAutomation() {
        if let page = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation") {
            NSWorkspace.shared.open(page)
        }
    }

    func animateAppearance() {
        let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let now = CACurrentMediaTime()
        for (index, row) in arrangedSubviews.filter({ !$0.isHidden }).enumerated() {
            row.wantsLayer = true
            guard let layer = row.layer else { continue }
            let duration = reduce ? 0.14 : 0.23
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0
            fade.toValue = 1
            fade.duration = duration
            let lift = CABasicAnimation(keyPath: "transform.translation.y")
            lift.fromValue = reduce ? 0 : 7
            lift.toValue = 0
            lift.duration = duration
            let group = CAAnimationGroup()
            group.animations = [fade, lift]
            group.duration = duration
            group.beginTime = layer.convertTime(now, from: nil) + (reduce ? 0 : Double(index) * 0.025 + 0.04)
            group.fillMode = .backwards
            group.timingFunction = CAMediaTimingFunction(name: .easeOut)
            layer.add(group, forKey: "playerEnter")
        }
    }

    func update(track: MusicTrack?, message: String?, image: NSImage?, tint: NSColor? = nil) {
        let previous = self.track
        let newTrack = track.map { previous?.isSameTrack(as: $0) != true } ?? (previous != nil)
        let changedArtwork = track?.cover != previous?.cover
        let changedPlay = previous?.playing != track?.playing
        if scrubber.isScrubbing && (newTrack || track?.timeline == nil) {
            scrubber.cancelScrub()
            scrubTrack = nil
            scrubbingEnded?()
        }
        self.track = track
        if newTrack || message != nil || (pendingSeek.map { (track?.timeline?.measuredAt ?? 0) >= $0.requestedAt } ?? false) {
            pendingSeek = nil
        }
        if newTrack || changedArtwork {
            cover.imageScaling = image == nil ? .scaleNone : .scaleProportionallyUpOrDown
            cover.image = image ?? NSImage(systemSymbolName: "music.note", accessibilityDescription: "Нет обложки")
        } else if cover.image == nil {
            cover.image = NSImage(systemSymbolName: "music.note", accessibilityDescription: "Нет обложки")
        }
        let heading = track?.title ?? "Музыка"
        let subtitle = message ?? track?.artist ?? "Apple Music · Spotify"
        if title.stringValue != heading { title.stringValue = heading }
        if artist.stringValue != subtitle { artist.stringValue = subtitle }
        title.toolTip = heading
        artist.toolTip = subtitle
        access.isHidden = message != MusicPlayback.accessMessage
        if newTrack || changedArtwork, window?.isVisible == true, previous != nil, let header { crossfade(header) }
        signal.isHidden = track == nil
        signal.update(playing: track?.playing == true, color: tint ?? .systemBlue)
        transport.isHidden = track == nil
        if changedPlay || toggle?.image == nil {
            toggle?.image = NSImage(systemSymbolName: track?.playing == true ? "pause.fill" : "play.fill", accessibilityDescription: nil)
            toggle?.setAccessibilityLabel(track?.playing == true ? "Пауза" : "Воспроизвести")
            if let toggle, previous != nil { crossfade(toggle) }
        }
        timeline.isHidden = track?.timeline == nil
        tick()
        if clock == nil && track?.timeline != nil {
            nextSync = ProcessInfo.processInfo.systemUptime + 5
            let clock = Timer(timeInterval: 0.25, target: self, selector: #selector(tick), userInfo: nil, repeats: true)
            clock.tolerance = 0.05
            RunLoop.main.add(clock, forMode: .common)
            self.clock = clock
        } else if track?.timeline == nil {
            clock?.invalidate()
            clock = nil
        }
    }

    private func crossfade(_ view: NSView) {
        view.wantsLayer = true
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0.42
        fade.toValue = 1
        fade.duration = 0.24
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        view.layer?.add(fade, forKey: "playerChange")
    }

    func stop() {
        clock?.invalidate()
        clock = nil
        signal.stop()
        scrubber.cancelScrub()
        scrubTrack = nil
    }

    @objc private func tick() {
        let now = ProcessInfo.processInfo.systemUptime
        // Give a queued mouseUp a chance to commit before cancelling a lost drag.
        let released = scrubber.isScrubbing && NSEvent.pressedMouseButtons & 1 == 0
        if released && missingRelease {
            scrubber.cancelScrub()
            scrubTrack = nil
            scrubbingEnded?()
        }
        missingRelease = released
        guard let track, let timing = track.timeline, !scrubber.isScrubbing else { return }
        if let pendingSeek, now - pendingSeek.requestedAt > 2.5 { self.pendingSeek = nil }
        let position = pendingSeek?.position ?? timing.position(at: now, playing: track.playing)
        scrubber.doubleValue = position / timing.duration
        let currentTime = Self.timeText(position), totalTime = Self.timeText(timing.duration)
        if elapsed.stringValue != currentTime { elapsed.stringValue = currentTime }
        if duration.stringValue != totalTime { duration.stringValue = totalTime }
        scrubber.setAccessibilityValueDescription("\(currentTime) из \(totalTime)")
        if clock != nil, now >= nextSync {
            nextSync = now + 5
            syncPosition?()
        }
    }

    @objc private func scrubberChanged() {
        if scrubber.isScrubbing {
            if let timing = scrubTrack?.timeline {
                elapsed.stringValue = Self.timeText(scrubber.doubleValue * timing.duration)
                scrubber.setAccessibilityValueDescription("\(elapsed.stringValue) из \(duration.stringValue)")
            }
        } else if let track, let timing = track.timeline {
            submitSeek(scrubber.doubleValue * timing.duration, in: track)
        }
    }

    private func finishScrubbing() {
        defer { scrubTrack = nil; scrubbingEnded?() }
        guard let track = scrubTrack, let timing = track.timeline, self.track?.isSameTrack(as: track) == true else { tick(); return }
        submitSeek(scrubber.doubleValue * timing.duration, in: track)
    }

    private func submitSeek(_ position: TimeInterval, in track: MusicTrack) {
        if seek?(position, track) == true {
            pendingSeek = (position, ProcessInfo.processInfo.systemUptime)
        }
        tick()
    }

    private static func timeText(_ value: TimeInterval) -> String {
        let seconds = Int(min(359_999, max(0, value)))
        if seconds >= 3_600 { return String(format: "%d:%02d:%02d", seconds / 3_600, (seconds / 60) % 60, seconds % 60) }
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

    @objc private func transportClick(_ button: NSButton) {
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let press = CAKeyframeAnimation(keyPath: "transform.scale")
            press.values = [1, 0.84, 1.06, 1]
            press.keyTimes = [0, 0.23, 0.61, 1]
            press.duration = 0.28
            button.layer?.add(press, forKey: "transportPress")
        }
        command?(MusicCommand.allCases[button.tag])
    }
}

private final class PlaybackSlider: NSSlider {
    private(set) var isScrubbing = false
    var onStart: (() -> Void)?
    var onEnd: (() -> Void)?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private var line: CGRect {
        CGRect(x: bounds.minX + 5, y: bounds.midY - 2, width: max(0, bounds.width - 10), height: 4)
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        isScrubbing = true
        onStart?()
        updateScrub(with: event)
    }

    override func mouseDragged(with event: NSEvent) {
        if isScrubbing { updateScrub(with: event) }
    }

    override func mouseUp(with event: NSEvent) {
        guard isScrubbing else { return }
        updateScrub(with: event)
        isScrubbing = false
        onEnd?()
    }

    func cancelScrub() { isScrubbing = false }

    private func updateScrub(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        doubleValue = min(1, max(0, (local.x - line.minX) / max(1, line.width)))
        needsDisplay = true
        _ = sendAction(action, to: target)
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.white.withAlphaComponent(NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast ? 0.62 : 0.40).setFill()
        NSBezierPath(roundedRect: line, xRadius: 2, yRadius: 2).fill()
        let filled = CGRect(origin: line.origin, size: CGSize(width: line.width * doubleValue, height: line.height))
        NSColor.white.withAlphaComponent(0.92).setFill()
        NSBezierPath(roundedRect: filled, xRadius: 2, yRadius: 2).fill()
        NSColor.white.setFill()
        NSBezierPath(ovalIn: CGRect(x: filled.maxX - 4, y: filled.midY - 4, width: 8, height: 8)).fill()
    }
}

private final class TrackWaveform: NSView {
    private let bars = (0..<5).map { _ in CALayer() }
    private var animated = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        for (index, bar) in bars.enumerated() {
            bar.frame = CGRect(x: 2 + CGFloat(index) * 4.5, y: 3, width: 2, height: 16)
            bar.cornerRadius = 1
            bar.transform = CATransform3DMakeScale(1, [0.34, 0.64, 1, 0.56, 0.34][index], 1)
            layer?.addSublayer(bar)
        }
    }

    required init?(coder: NSCoder) { nil }

    func update(playing: Bool, color: NSColor) {
        let motion = playing && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for bar in bars { bar.backgroundColor = color.withAlphaComponent(playing ? 1 : 0.52).cgColor }
        CATransaction.commit()
        guard motion != animated else { return }
        if !motion { stop(); return }
        animated = true
        for (index, bar) in bars.enumerated() {
            let animation = CAKeyframeAnimation(keyPath: "transform.scale.y")
            animation.values = [0.38, 0.90, 0.51, 0.73, 0.38]
            animation.timingFunctions = Array(repeating: CAMediaTimingFunction(name: .easeInEaseOut), count: 4)
            animation.duration = 0.68 + Double(index % 3) * 0.16
            animation.timeOffset = Double(index) * 0.13
            animation.repeatCount = .infinity
            bar.add(animation, forKey: "playing")
        }
    }

    func stop() {
        for bar in bars { bar.removeAnimation(forKey: "playing") }
        animated = false
    }

}

extension NSColor {
    static func coverTint(_ data: Data?) -> NSColor? {
        guard let data, let rep = NSBitmapImageRep(data: data), rep.pixelsWide > 0, rep.pixelsHigh > 0 else { return nil }
        var weights = [Int: CGFloat]()
        var colors = [Int: NSColor]()
        for x in stride(from: 0, to: rep.pixelsWide, by: max(1, rep.pixelsWide / 12)) {
            for y in stride(from: 0, to: rep.pixelsHigh, by: max(1, rep.pixelsHigh / 12)) {
                guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), c.alphaComponent > 0.5 else { continue }
                let bucket = Int(c.hueComponent * 11) + (c.saturationComponent < 0.15 ? 12 : 0)
                weights[bucket, default: 0] += 0.08 + c.saturationComponent * c.brightnessComponent
                colors[bucket] = c
            }
        }
        guard let key = weights.max(by: { $0.value < $1.value })?.key, let c = colors[key] else { return nil }
        return NSColor(srgbRed: c.redComponent, green: c.greenComponent, blue: c.blueComponent, alpha: 1)
            .blended(withFraction: 0.15, of: .white)
    }
}
