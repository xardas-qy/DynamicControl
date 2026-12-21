import AppKit
import Darwin

struct PartialDownload: Equatable, Sendable {
    let url: URL
    let name: String
    let bytes: Int64?
}

struct TransferState: Equatable {
    enum Monitoring { case off, watching, unavailable }
    var monitoring = Monitoring.off
    var downloads: [PartialDownload] = []
    var files: [URL] = []
}

// The watcher and its timer live on a utility queue. Idle folders are event-driven.
final class DownloadWatcher: @unchecked Sendable {
    static var folder: URL {
        FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads", isDirectory: true)
    }
    private let folder: URL
    private let publish: @Sendable ([PartialDownload]?) -> Void
    private let queue = DispatchQueue(label: "DisplayControl downloads", qos: .utility)
    private var source: DispatchSourceFileSystemObject?
    private var timer: DispatchSourceTimer?
    private var previous: [PartialDownload]?

    init(folder: URL = DownloadWatcher.folder, publish: @escaping @Sendable ([PartialDownload]?) -> Void) {
        self.folder = folder
        self.publish = publish
    }

    func start() {
        queue.async { [self] in
            guard source == nil else { return }
            let fd = open(folder.path, O_EVTONLY | O_CLOEXEC)
            guard fd >= 0 else { publish(nil); return }
            let watcher = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: fd, eventMask: [.write, .rename, .delete, .revoke], queue: queue
            )
            watcher.setCancelHandler { Darwin.close(fd) }
            watcher.setEventHandler { [weak self] in self?.folderChanged() }
            source = watcher
            watcher.resume()
            refresh()
        }
    }

    func stop() { queue.async { [self] in closeSources() } }

    private func closeSources() {
        source?.cancel()
        source = nil
        timer?.cancel()
        timer = nil
        previous = nil
    }

    private func folderChanged() {
        guard let source else { return }
        if !source.data.intersection([.rename, .delete, .revoke]).isEmpty {
            closeSources()
            publish(nil)
        } else {
            armRefresh(after: .milliseconds(300))
        }
    }

    private func armRefresh(after delay: DispatchTimeInterval) {
        guard timer == nil else { return }
        let next = DispatchSource.makeTimerSource(queue: queue)
        next.schedule(deadline: .now() + delay, leeway: .milliseconds(150))
        next.setEventHandler { [weak self] in
            guard let self else { return }
            timer?.cancel()
            timer = nil
            if source != nil { refresh() }
        }
        timer = next
        next.resume()
    }

    private func refresh() {
        guard let downloads = Self.scan(folder) else {
            closeSources()
            publish(nil)
            return
        }
        if previous != downloads {
            previous = downloads
            publish(downloads)
        }
        if !downloads.isEmpty { armRefresh(after: .seconds(1)) }
    }

    static func scan(_ folder: URL, now: Date = Date()) -> [PartialDownload]? {
        let keys: Set<URLResourceKey> = [.isSymbolicLinkKey, .isRegularFileKey, .isDirectoryKey, .fileSizeKey, .contentModificationDateKey]
        var failed = false
        guard let entries = FileManager.default.enumerator(
            at: folder, includingPropertiesForKeys: [],
            options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants, .skipsPackageDescendants],
            errorHandler: { _, _ in failed = true; return false }
        ) else { return nil }

        var downloads: [PartialDownload] = []
        for entry in entries.prefix(4096) {
            guard let url = entry as? URL else { continue }
            let ext = url.pathExtension.lowercased()
            guard ["crdownload", "part", "download"].contains(ext),
                  let fields = try? url.resourceValues(forKeys: keys),
                  fields.isSymbolicLink != true,
                  fields.isRegularFile == true || (ext == "download" && fields.isDirectory == true),
                  let lastWrite = fields.contentModificationDate, (-5..<1800).contains(now.timeIntervalSince(lastWrite)) else { continue }
            downloads.append(PartialDownload(url: url, name: url.deletingPathExtension().lastPathComponent,
                                             bytes: fields.isRegularFile == true ? fields.fileSize.map(Int64.init) : nil))
            if downloads.count == 32 { break }
        }
        if failed { return nil }
        return downloads.sorted { $0.url.path < $1.url.path }
    }
}

@MainActor
enum DroppedFiles {
    static func canRead(_ sender: any NSDraggingInfo) -> Bool {
        sender.draggingSourceOperationMask.contains(.copy)
            && sender.draggingPasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
    }

    static func read(_ sender: any NSDraggingInfo) -> [URL] {
        guard canRead(sender) else { return [] }
        let objects = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
        return (objects as? [URL] ?? []).filter(\.isFileURL).prefix(20).map(\.standardizedFileURL)
    }
}
