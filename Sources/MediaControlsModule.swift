import AppKit

@MainActor
final class MediaControlsModule: NotchModule {
    private let devices = DispatchQueue(label: "DisplayControl media devices", qos: .userInitiated)
    private var publish: ((NotchEvent) -> Void)?
    private var input: HUDReplacement?
    private var outputMonitor: VolumeOutputMonitor?
    private var feedbackTask: Task<Void, Never>?
    private var generation = 0
    private(set) var isActive = false
    var failed: ((String) -> Void)?

    func start(publish: @escaping (NotchEvent) -> Void) {
        self.publish = publish
        connect()
    }

    func stop() {
        publish = nil
        disconnect()
    }

    func connect() {
        guard publish != nil else { return }
        guard AXIsProcessTrusted() else {
            trace("media", "accessibility permission missing")
            if input != nil { disconnect() }
            return
        }
        guard input == nil else { return }

        let version = generation
        let (levels, feedback) = AsyncStream<LevelIndicator>.makeStream(bufferingPolicy: .bufferingNewest(1))
        feedbackTask = Task { [weak self] in
            for await level in levels {
                guard let self, self.generation == version else { return }
                trace("media", "feedback delivered to UI \(level.diagnosticSummary)")
                self.publish?(.level(level))
            }
        }
        let next = HUDReplacement(queue: devices) { level in
            if case .dropped = feedback.yield(level) {
                trace("media", "coalesced stale UI feedback")
            }
        } started: { [weak self] in
            DispatchQueue.main.async {
                guard let self, self.generation == version else { return }
                self.isActive = true
                trace("media", "replacement active generation=\(version)")
            }
        } ended: { [weak self] message in
            DispatchQueue.main.async {
                guard let self, self.generation == version else { return }
                self.stop()
                self.failed?(message)
            }
        }
        input = next
        next.start()
        let monitor = VolumeOutputMonitor(changed: { [weak next] in next?.refreshAudio() }) { [weak self] output in
            DispatchQueue.main.async {
                guard let self, self.generation == version else { return }
                self.publish?(.volumeOutput(output))
            }
        }
        outputMonitor = monitor
        monitor.start()
    }

    func screenChanged() {
        input?.refreshBrightness()
    }

    private func disconnect() {
        generation += 1
        isActive = false
        input?.stop()
        input = nil
        feedbackTask?.cancel()
        feedbackTask = nil
        outputMonitor?.stop()
        outputMonitor = nil
    }
}
