import AppKit
import ImageIO

enum MusicCommand: String, CaseIterable {
    case previous = "previous track", toggle = "playpause", next = "next track"
}

struct MusicTrack: Equatable, Sendable {
    let player: String
    let title: String
    let artist: String
    let playing: Bool
    var identity = ""
    var cover: Data?
    var timeline: PlaybackTimeline?

    func isSameTrack(as other: Self) -> Bool {
        player == other.player && identity == other.identity && title == other.title && artist == other.artist
    }
}

struct PlaybackTimeline: Equatable, Sendable {
    let duration: TimeInterval
    let position: TimeInterval
    let measuredAt: TimeInterval

    init?(duration: TimeInterval, position: TimeInterval, measuredAt: TimeInterval) {
        guard duration.isFinite, duration > 0, position.isFinite, position >= 0, measuredAt.isFinite else { return nil }
        self.duration = duration
        self.position = min(position, duration)
        self.measuredAt = measuredAt
    }

    func position(at time: TimeInterval, playing: Bool) -> TimeInterval {
        min(duration, position + (playing ? max(0, time - measuredAt) : 0))
    }
}

private func fourCC(_ string: String) -> UInt32 {
    string.utf8.reduce(0) { ($0 << 8) | UInt32($1) }
}

// Send to a running PID. Reading metadata or pressing a transport button cannot launch another player.
private struct PlayerEvents {
    let bundle: String
    let pid: pid_t
    let codes: [String: String]
    typealias Descriptor = NSAppleEventDescriptor

    init?(_ app: NSRunningApplication) {
        guard let id = app.bundleIdentifier, let url = app.bundleURL else { return nil }
        pid = app.processIdentifier
        bundle = id
        guard let dictionary = Bundle(url: url)?.urls(forResourcesWithExtension: "sdef", subdirectory: nil)?.first,
              let xml = try? XMLDocument(contentsOf: dictionary, options: [.nodeLoadExternalEntitiesNever]),
              let nodes = try? xml.nodes(forXPath: "//*[@name and @code]") else { return nil }
        var result: [String: String] = [:]
        for case let node as XMLElement in nodes {
            if let name = node.attribute(forName: "name")?.stringValue?.lowercased(),
               let code = node.attribute(forName: "code")?.stringValue {
                let key = (node.name ?? "") + ":" + name
                if result[key] == nil { result[key] = code }
            }
        }
        codes = result
    }

    private func spec(_ want: String, form: String, key: Descriptor, container: Descriptor?) -> Descriptor? {
        let record = Descriptor.record()
        for (field, value) in [("want", Descriptor(typeCode: fourCC(want))), ("form", Descriptor(enumCode: fourCC(form))),
                               ("seld", key), ("from", container ?? Descriptor.null())] {
            record.setDescriptor(value, forKeyword: fourCC(field))
        }
        return record.coerce(toDescriptorType: fourCC("obj "))
    }

    private func property(_ name: String, in item: Descriptor? = nil) -> Descriptor? {
        guard let code = codes["property:" + name] else { return nil }
        return spec("prop", form: "prop", key: Descriptor(typeCode: fourCC(code)), container: item)
    }

    func send(_ code: String, object: Descriptor? = nil, value: Descriptor? = nil) throws -> Descriptor? {
        let event = Descriptor(eventClass: fourCC(String(code.prefix(4))), eventID: fourCC(String(code.suffix(4))),
                               targetDescriptor: Descriptor(processIdentifier: pid), returnID: -1, transactionID: 0)
        if let object { event.setParam(object, forKeyword: fourCC("----")) }
        if let value { event.setParam(value, forKeyword: fourCC("data")) }
        try Task.checkCancellation()
        let reply = try event.sendEvent(options: [.waitForReply, .canInteract], timeout: 1.5)
        if let error = reply.paramDescriptor(forKeyword: fourCC("errn")), error.int32Value != 0 {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(error.int32Value))
        }
        return reply.paramDescriptor(forKeyword: fourCC("----"))
    }

    private func read(_ descriptor: Descriptor?) throws -> Descriptor? {
        guard let descriptor else { return nil }
        return try send("coregetd", object: descriptor)
    }

    func snapshot(previous: MusicTrack?) throws -> (MusicTrack, URL?)? {
        guard let state = try read(property("player state"))?.enumCodeValue,
              let play = codes["enumerator:playing"], let pause = codes["enumerator:paused"],
              state == fourCC(play) || state == fourCC(pause), let track = property("current track"),
              let title = try read(property("name", in: track))?.stringValue, !title.isEmpty else { return nil }
        let artist = (try? read(property("artist", in: track))?.stringValue) ?? ""
        var result = MusicTrack(player: bundle, title: title, artist: artist, playing: state == fourCC(play))
        result.identity = (try? read(property(identityProperty, in: track))?.stringValue) ?? ""
        if let duration = try? number(property("duration", in: track)),
           let position = try? number(property("player position")) {
            let seconds = bundle == "com.spotify.client" ? duration / 1_000 : duration
            result.timeline = PlaybackTimeline(duration: seconds, position: position,
                                               measuredAt: ProcessInfo.processInfo.systemUptime)
        }
        if let previous, result.isSameTrack(as: previous), let cover = previous.cover {
            result.cover = cover
            return (result, nil)
        }
        if bundle == "com.apple.Music", let artwork = codes["class:artwork"],
           let first = spec(artwork, form: "indx", key: Descriptor(int32: 1), container: track) {
            for propertyName in ["raw data", "data"] {
                guard let data = try? read(property(propertyName, in: first))?.data,
                      let cover = Self.thumbnail(data) else { continue }
                result.cover = cover
                break
            }
        }
        let address = bundle == "com.spotify.client" ? try? read(property("artwork url", in: track))?.stringValue : nil
        return (result, address.flatMap { URL(string: $0) })
    }

    private var identityProperty: String { bundle == "com.apple.Music" ? "persistent id" : "id" }

    private func number(_ descriptor: Descriptor?) throws -> Double? {
        try read(descriptor)?.coerce(toDescriptorType: fourCC("doub"))?.doubleValue
    }

    func seek(to seconds: TimeInterval, in expected: MusicTrack) throws -> Bool {
        guard let current = property("current track"), let position = property("player position") else { return false }
        if !expected.identity.isEmpty {
            guard try read(property(identityProperty, in: current))?.stringValue == expected.identity else { return false }
        } else {
            guard try read(property("name", in: current))?.stringValue == expected.title,
                  try read(property("artist", in: current))?.stringValue == expected.artist else { return false }
        }
        _ = try send("coresetd", object: position, value: Descriptor(double: seconds))
        return true
    }

    static func thumbnail(_ data: Data) -> Data? {
        guard data.count <= 12_000_000, let source = CGImageSourceCreateWithData(data as CFData, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 96,
                kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary) else { return nil }
        return NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])
    }
}

private final class ArtworkRequest: NSObject, URLSessionTaskDelegate {
    static func allowed(_ url: URL?) -> Bool {
        guard let url else { return false }
        return url.scheme == "https" && url.host == "i.scdn.co" && url.user == nil
            && url.password == nil && (url.port == nil || url.port == 443)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(Self.allowed(request.url) ? request : nil)
    }

    static func image(at url: URL) async throws -> Data? {
        try Task.checkCancellation()
        guard allowed(url) else { return nil }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForResource = 6
        config.timeoutIntervalForRequest = 3
        config.httpShouldSetCookies = false
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(from: url, delegate: ArtworkRequest())
        let limit = 2_000_000
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              response.expectedContentLength <= limit else { return nil }
        var data = Data()
        for try await byte in bytes {
            guard data.count < limit else { return nil }
            data.append(byte)
        }
        return PlayerEvents.thumbnail(data)
    }
}

@MainActor
final class MusicPlayback: NSObject {
    nonisolated private static let ids = ["com.apple.Music", "com.spotify.client"]
    static let accessMessage = "Нужен доступ к плееру"
    private var failedTrack: MusicTrack?
    private var preferred: String?
    private var reader: Task<Void, Never>?
    private var dirty = false
    private var active = false
    private var commandTask: Task<Void, Never>?
    private var inCommand: Bool { commandTask != nil }
    private var commandVersion = 0
    private(set) var track: MusicTrack?
    private(set) var message: String?
    var changed: (() -> Void)?

    func start() {
        guard !active else { return }
        trace("music", "start")
        active = true
        for name in ["com.apple.Music.playerInfo", "com.spotify.client.PlaybackStateChanged"] {
            DistributedNotificationCenter.default().addObserver(self, selector: #selector(playerEvent(_:)), name: .init(name), object: nil)
        }
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(appEvent(_:)), name: name, object: nil)
        }
        refresh()
    }

    func stop() {
        trace("music", "stop")
        active = false
        reader?.cancel()
        commandTask?.cancel()
        dirty = false
        track = nil
        failedTrack = nil
        message = nil
        changed?()
        DistributedNotificationCenter.default().removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    @objc nonisolated private func playerEvent(_ note: Notification) {
        let id = note.name.rawValue.hasPrefix("com.spotify") ? Self.ids[1] : Self.ids[0]
        Task { @MainActor [weak self] in
            self?.preferred = id
            self?.refresh()
        }
    }

    @objc nonisolated private func appEvent(_ note: Notification) {
        guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              Self.ids.contains(app.bundleIdentifier ?? "") else { return }
        Task { @MainActor [weak self] in self?.refresh() }
    }

    func refresh() {
        guard active else { return }
        dirty = true
        guard reader == nil, !inCommand else { return }
        reader = Task {
            while dirty && !inCommand && !Task.isCancelled {
                dirty = false
                trace("music", "read requested")
                let ordered = [preferred].compactMap { $0 } + Self.ids.filter { $0 != preferred }
                let previous = track
                let version = commandVersion
                let job = Task.detached(priority: .utility) { () -> (MusicTrack?, Bool) in
                    var selection: (MusicTrack, URL?)?
                    var denied = false
                    for id in ordered {
                        guard !Task.isCancelled else { return (nil, false) }
                        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: id).first,
                              let api = PlayerEvents(app) else { continue }
                        do {
                            if let candidate = try api.snapshot(previous: previous), selection == nil || candidate.0.playing {
                                selection = candidate
                                if candidate.0.playing { break }
                            }
                        } catch { denied = denied || [-1743, -1744].contains((error as NSError).code) }
                    }
                    guard let selection else { return (nil, denied) }
                    var track = selection.0
                    let url = selection.1
                    if let url { track.cover = try? await ArtworkRequest.image(at: url) }
                    return (track, denied)
                }
                let result = await withTaskCancellationHandler {
                    await job.value
                } onCancel: { job.cancel() }
                trace("music", "read complete available=\(result.0 != nil) playing=\(result.0?.playing == true) denied=\(result.1)")
                guard !Task.isCancelled else { break }
                guard commandVersion == version else { continue }
                if let failedTrack, result.0?.isSameTrack(as: failedTrack) != true { self.failedTrack = nil }
                let error = result.0 == nil && result.1 ? Self.accessMessage :
                    (failedTrack == nil ? nil : "Плеер не принял команду")
                if track != result.0 || message != error {
                    track = result.0
                    message = error
                    changed?()
                }
            }
            reader = nil
            if active && dirty && !inCommand { refresh() }
        }
    }

    func perform(_ command: MusicCommand) {
        trace("music", "command \(command.rawValue)")
        _ = execute { api in
            guard let code = api.codes["command:" + command.rawValue] else { return false }
            _ = try api.send(code)
            return true
        }
    }

    func seek(to position: TimeInterval, track expected: MusicTrack) -> Bool {
        trace("music", "seek requested")
        guard position.isFinite, let current = track, current.isSameTrack(as: expected),
              let timeline = current.timeline else { return false }
        let seconds = max(0, min(position, timeline.duration))
        return execute { api in try api.seek(to: seconds, in: expected) }
    }

    private func execute(_ operation: @escaping @Sendable (PlayerEvents) throws -> Bool) -> Bool {
        guard active, !inCommand, let id = track?.player,
              let app = NSRunningApplication.runningApplications(withBundleIdentifier: id).first else { return false }
        commandVersion += 1
        commandTask = Task {
            let job = Task.detached(priority: .userInitiated) {
                guard !Task.isCancelled, let api = PlayerEvents(app) else { return false }
                return (try? operation(api)) == true
            }
            let success = await withTaskCancellationHandler {
                await job.value
            } onCancel: { job.cancel() }
            commandTask = nil
            trace("music", "command complete success=\(success)")
            guard active else { return }
            if success { failedTrack = nil }
            if !success && !Task.isCancelled {
                failedTrack = track
                message = "Плеер не принял команду"
                changed?()
            }
            refresh()
        }
        return true
    }
}
