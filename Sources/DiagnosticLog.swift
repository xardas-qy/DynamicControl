import Darwin
import Foundation
import os

/// Event recording never waits for the file system, including from the Quartz callback.
final class DiagnosticLog: @unchecked Sendable {
    static let directory = Bundle.main.bundleURL.deletingLastPathComponent()
        .appendingPathComponent("logs", isDirectory: true)
    static let shared = DiagnosticLog(directory: directory)

    enum KeyEvent {
        case up(Int32, Bool)
        case muteRepeat(Bool)
        case down(Int32, Bool, UInt64, HUDCommandBuffer.Submission)

        var message: String {
            switch self {
            case let .up(code, consumed): "up code=\(code) consumed=\(consumed)"
            case let .muteRepeat(consumed): "mute repeat consumed=\(consumed)"
            case let .down(code, repeated, id, result):
                "down code=\(code) repeat=\(repeated) id=\(id) result=\(result.rawValue)"
            }
        }
    }

    private struct Entry {
        let wallTime: Date
        let uptime: TimeInterval
        let category: String
        let message: String
        let key: KeyEvent?
    }

    private struct State {
        var entries: [Entry] = []
        var dropped = 0
        var enabled = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let queue = DispatchQueue(label: "DisplayControl diagnostics", qos: .utility)
    private let wake: DispatchSourceUserDataAdd
    private let skippedKeys: DispatchSourceUserDataAdd
    private let directory: URL
    private let maxBytes = 4 * 1024 * 1024
    private let day = DateFormatter()
    private let timestamp = ISO8601DateFormatter()
    private var currentFile: URL?
    private var handle: FileHandle?
    private var bytesWritten = 0
    private var retryAfter: Date?

    init(directory: URL) {
        self.directory = directory
        day.locale = Locale(identifier: "en_US_POSIX")
        day.timeZone = TimeZone(secondsFromGMT: 0)
        day.dateFormat = "yyyy-MM-dd"
        timestamp.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        wake = DispatchSource.makeUserDataAddSource(queue: queue)
        skippedKeys = DispatchSource.makeUserDataAddSource(queue: queue)
        skippedKeys.setEventHandler { [weak self] in
            guard let self else { return }
            record("log", "skippedKeyRecords=\(skippedKeys.data) (queue busy)")
        }
        skippedKeys.activate()
        wake.setEventHandler { [weak self] in self?.drain() }
        wake.activate()
    }

    func start() {
        state.withLock { $0.enabled = true }
    }

    func record(_ category: String, _ message: String, key: KeyEvent? = nil) {
        let entry = Entry(wallTime: Date(), uptime: ProcessInfo.processInfo.systemUptime,
                          category: category, message: message, key: key)
        let append: @Sendable (inout State) -> Bool = { state in
            guard state.enabled else { return false }
            guard state.entries.count < 2048 else {
                state.dropped += 1
                return false
            }
            state.entries.append(entry)
            return true
        }
        // Only Quartz must fail immediately on contention. No formatting or I/O under this lock.
        if key != nil {
            guard let accepted = state.withLockIfAvailable(append) else {
                skippedKeys.add(data: 1)
                return
            }
            if accepted { wake.add(data: 1) }
        } else if state.withLock(append) {
            wake.add(data: 1)
        }
    }

    func flush(completion: @escaping @Sendable () -> Void = {}) {
        queue.async { [self] in
            drain()
            completion()
        }
    }

    func writeSwipeReport(_ report: String, completion: @escaping @Sendable (Bool) -> Void) {
        queue.async { [self] in
            do {
                let folder = try openDirectory()
                defer { close(folder) }
                let temporary = ".Swipe-" + UUID().uuidString
                let fd = openat(folder, temporary, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC | O_NOFOLLOW, 0o600)
                guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
                defer { unlinkat(folder, temporary, 0) }
                let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                try file.write(contentsOf: Data(report.utf8))
                try file.close()
                guard renameat(folder, temporary, folder, "Swipe.log") == 0 else {
                    throw CocoaError(.fileWriteUnknown)
                }
                completion(true)
            } catch {
                record("log", "swipe report write failed")
                completion(false)
            }
        }
    }

    private func drain() {
        let (entries, dropped) = state.withLock { state in
            let batch = (state.entries, state.dropped)
            state.entries = []
            state.dropped = 0
            return batch
        }
        guard !entries.isEmpty || dropped > 0 else { return }
        if let retryAfter, Date() < retryAfter { return }

        var lines = ""
        for entry in entries {
            let message = String(decoding: (entry.key?.message ?? entry.message).utf8.prefix(800), as: UTF8.self)
                .replacingOccurrences(of: "\n", with: " ")
                .replacingOccurrences(of: "\r", with: " ")
            lines += "\(timestamp.string(from: entry.wallTime)) +\(String(format: "%.3f", entry.uptime)) [\(entry.category)] \(message)\n"
        }
        if dropped > 0 { lines += "\(timestamp.string(from: Date())) [log] dropped=\(dropped) (queue full)\n" }
        let data = Data(lines.utf8)
        do {
            try openFileIfNeeded(for: Date(), incomingBytes: data.count)
            try handle?.write(contentsOf: data)
            bytesWritten += data.count
            retryAfter = nil
        } catch {
            try? handle?.close()
            handle = nil
            currentFile = nil
            retryAfter = Date().addingTimeInterval(60)
            NSLog("DisplayControl: diagnostic log write failed: %@", error.localizedDescription)
        }
    }

    private func openDirectory() throws -> Int32 {
        guard mkdir(directory.path, 0o700) == 0 || errno == EEXIST else {
            throw CocoaError(.fileWriteNoPermission)
        }
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o022 == 0 else {
            close(fd)
            throw CocoaError(.fileWriteNoPermission)
        }
        return fd
    }

    private func safeFile(_ info: stat) -> Bool {
        (info.st_mode & S_IFMT) == S_IFREG && info.st_nlink == 1 && info.st_uid == getuid()
    }

    private func isLog(_ name: String, in folder: Int32) -> Bool {
        guard name.wholeMatch(of: /DisplayControl-[0-9]{4}-[0-9]{2}-[0-9]{2}-[0-9]{4}\.log/) != nil else {
            return false
        }
        var info = stat()
        return fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) == 0 && safeFile(info)
    }

    private func openFileIfNeeded(for date: Date, incomingBytes: Int) throws {
        let prefix = "DisplayControl-" + day.string(from: date) + "-"
        if let currentFile, currentFile.lastPathComponent.hasPrefix(prefix), handle != nil,
           bytesWritten + incomingBytes <= maxBytes { return }

        try handle?.close()
        handle = nil
        let folder = try openDirectory()
        defer { close(folder) }
        let files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            .filter { isLog($0, in: folder) }.sorted()
        let last = files.last(where: { $0.hasPrefix(prefix) })
        let start = last.flatMap { Int($0.dropFirst(prefix.count).prefix(4)) } ?? 0
        for index in start...9999 {
            let name = prefix + String(format: "%04d", index) + ".log"
            let flags = O_WRONLY | O_APPEND | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK
            let fd = openat(folder, name, flags | O_CREAT | O_EXCL, 0o600)
            let descriptor: Int32
            if fd >= 0 {
                descriptor = fd
            } else {
                guard errno == EEXIST else { throw CocoaError(.fileWriteUnknown) }
                guard isLog(name, in: folder) else { continue }
                descriptor = openat(folder, name, flags)
                guard descriptor >= 0 else { continue }
            }
            var info = stat()
            guard fstat(descriptor, &info) == 0, safeFile(info), info.st_size <= maxBytes - incomingBytes,
                  fchmod(descriptor, 0o600) == 0 else {
                close(descriptor)
                continue
            }
            handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            currentFile = directory.appendingPathComponent(name)
            bytesWritten = Int(info.st_size)
            let older = files.filter { $0 != name }
            for old in older.dropLast(23) where isLog(old, in: folder) {
                // Never recurse into a replacement directory.
                unlinkat(folder, old, 0)
            }
            return
        }
        throw CocoaError(.fileWriteUnknown)
    }
}

func trace(_ category: String, _ message: String) {
    DiagnosticLog.shared.record(category, message)
}
