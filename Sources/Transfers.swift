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
    static let capacity = 20
    var files: [URL] = []
    var feedback: String?
    var available: Int { max(0, Self.capacity - files.count) }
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
    static let filenames = NSPasteboard.PasteboardType("NSFilenamesPboardType")
    static let promises = NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) }
    static let types: [NSPasteboard.PasteboardType] = [.fileURL, filenames, .URL] + promises

    static func operation(mask: NSDragOperation) -> NSDragOperation {
        // The shelf only keeps references. Never tell a source to move or delete an original.
        for op in [NSDragOperation.copy, .link, .generic] where mask.contains(op) { return op }
        return []
    }

    static func supports(_ pasteboard: NSPasteboard) -> Bool {
        if pasteboard.availableType(from: [.fileURL, filenames] + promises) != nil { return true }
        return pasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
    }

    static func read(_ pasteboard: NSPasteboard) -> [URL] { batch(pasteboard).urls }

    static func batch(_ pasteboard: NSPasteboard) -> (urls: [URL], offered: Int) {
        let objects = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
        let limit = TransferState.capacity
        var offered = objects?.count ?? 0
        var urls = (objects ?? []).prefix(limit).compactMap { $0 as? URL }.filter(\.isFileURL)
        if urls.isEmpty {
            let items = pasteboard.pasteboardItems ?? []
            offered = items.count
            for item in items.prefix(limit) {
                guard let string = item.string(forType: .fileURL) ?? item.string(forType: .URL),
                      let url = URL(string: string), url.isFileURL else { continue }
                urls.append(url)
            }
        }
        if urls.isEmpty, let paths = pasteboard.propertyList(forType: filenames) as? [String] {
            offered = paths.count
            urls = paths.prefix(limit).filter { $0.hasPrefix("/") }.map { URL(fileURLWithPath: $0) }
        }
        return (urls.map(\.standardizedFileURL), offered)
    }
}

/// A single destination covers the whole content view, including its padding and child controls.
class FileDropView: NSView {
    var receiveDrop: ((NSPasteboard) -> Bool)? {
        didSet {
            if receiveDrop == nil {
                resetDrop()
                unregisterDraggedTypes()
            } else if oldValue == nil {
                registerForDraggedTypes(DroppedFiles.types)
            }
        }
    }
    var canAcceptFiles: (() -> Bool)?
    var dragHover: ((Bool) -> Void)?
    private var sequence: Int?
    private var supported = false
    private var operation: NSDragOperation = []
    private var targeted = false
    private var releaseCheck: Task<Void, Never>?

    private func updateTarget(_ active: Bool) {
        guard targeted != active else { return }
        targeted = active
        releaseCheck?.cancel()
        releaseCheck = nil
        if active {
            // A missing exit/end must not keep hover and HUD updates suspended.
            // Only observe the button while a destination is active, never infer a drop.
            releaseCheck = Task { [weak self] in
                var released = false
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                    guard let self, self.targeted, !Task.isCancelled else { return }
                    let buttonUp = NSEvent.pressedMouseButtons & 1 == 0
                    if released && buttonUp {
                        self.resetDrop(reason: "missing end")
                        return
                    }
                    released = buttonUp
                }
            }
        }
        dragHover?(active)
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        sequence = sender.draggingSequenceNumber
        supported = receiveDrop != nil && canAcceptFiles?() != false && !(sender.draggingSource is NSTableView) && DroppedFiles.supports(sender.draggingPasteboard)
        let op = draggingUpdated(sender)
        trace("files", "entered target=\(type(of: self)) id=\(sender.draggingSequenceNumber) supported=\(supported) mask=\(sender.draggingSourceOperationMask.rawValue) operation=\(op.rawValue)")
        return op
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard sequence == sender.draggingSequenceNumber else { return [] }
        operation = supported ? DroppedFiles.operation(mask: sender.draggingSourceOperationMask) : []
        updateTarget(!operation.isEmpty)
        return operation
    }

    override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        let accepted = canCommit(sender)
        trace("files", "prepare target=\(type(of: self)) id=\(sender.draggingSequenceNumber) mask=\(sender.draggingSourceOperationMask.rawValue) accepted=\(accepted)")
        return accepted
    }

    // Negotiate during entered/updated. At mouse-up the source may have
    // cleared its mask. Only commit the last accepted operation for this drag.
    private func canCommit(_ sender: any NSDraggingInfo) -> Bool {
        guard sequence == sender.draggingSequenceNumber, !operation.isEmpty else { return false }
        let mask = sender.draggingSourceOperationMask
        return mask.isEmpty || mask.contains(operation)
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        if let sender, sequence != sender.draggingSequenceNumber { return }
        resetDrop(reason: "exited")
    }

    override func draggingEnded(_ sender: any NSDraggingInfo) {
        guard sequence == sender.draggingSequenceNumber else { return }
        resetDrop(reason: "ended")
    }

    func resetDrop(reason: String = "reset") {
        if let sequence {
            trace("files", "\(reason) target=\(type(of: self)) id=\(sequence) operation=\(operation.rawValue)")
        }
        sequence = nil
        supported = false
        operation = []
        updateTarget(false)
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        guard sequence == sender.draggingSequenceNumber else { return false }
        defer { resetDrop(reason: "finished") }
        guard canCommit(sender), let receiveDrop else { return false }
        let accepted = receiveDrop(sender.draggingPasteboard)
        trace("files", "drop target=\(type(of: self)) id=\(sender.draggingSequenceNumber) accepted=\(accepted)")
        return accepted
    }
}

@MainActor
final class FileShelfReceiver {
    private let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "DisplayControl file promises"
        queue.maxConcurrentOperationCount = 2
        return queue
    }()
    private var generation = 0
    var deliver: (([URL], Int) -> Void)?
    var feedback: ((String) -> Void)?
    var available: () -> Int = { TransferState.capacity }

    private func report(_ message: String) {
        let token = generation
        DispatchQueue.main.async { [weak self] in
            guard let self, self.generation == token else { return }
            self.feedback?(message)
        }
    }

    func reset() { generation &+= 1 }

    // Called synchronously by performDragOperation. AppKit only allows a
    // promised file to be requested inside a real destination callback.
    func accept(_ pasteboard: NSPasteboard) -> Bool {
        guard deliver != nil else { return false }
        let token = generation
        let room = available()
        guard room > 0 else {
            report("Полка заполнена. Освободи место.")
            return false
        }
        let (urls, offered) = DroppedFiles.batch(pasteboard)
        if !urls.isEmpty {
            // Snapshot the URLs while the pasteboard is valid, then return
            // control to the source before opening or relaying out a window.
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == token else { return }
                self.deliver?(urls, offered)
            }
            return true
        }
        // Some apps only create the attachment after a successful drop.
        guard let receivers = pasteboard.readObjects(forClasses: [NSFilePromiseReceiver.self]) as? [NSFilePromiseReceiver],
              !receivers.isEmpty else {
            report("Файл недоступен. Добавь его через меню.")
            return false
        }
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("DisplayControl-" + UUID().uuidString, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
        } catch {
            report("Не удалось сохранить вложение")
            trace("files", "temporary folder creation failed")
            return false
        }
        trace("files", "receiving promised files count=\(min(room, receivers.count))")
        if receivers.count > room { report("Свободных мест — \(room) из \(receivers.count)") }
        for receiver in receivers.prefix(room) {
            receiver.receivePromisedFiles(atDestination: folder, options: [:], operationQueue: queue) { [weak self] url, error in
                guard error == nil, url.isFileURL,
                      url.resolvingSymlinksInPath().deletingLastPathComponent().path == folder.resolvingSymlinksInPath().path,
                      FileManager.default.fileExists(atPath: url.path) else {
                    trace("files", "promised file unavailable")
                    DispatchQueue.main.async {
                        guard let self, self.generation == token else { return }
                        self.feedback?("Вложение недоступно. Повтори перенос.")
                    }
                    return
                }
                DispatchQueue.main.async {
                    guard let self, self.generation == token else { return }
                    self.deliver?([url], 1)
                }
            }
        }
        return true
    }
}
