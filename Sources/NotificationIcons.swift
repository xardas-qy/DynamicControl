import AppKit

@MainActor
final class NotificationIcons {
    static let shared = NotificationIcons()

    struct Application {
        let url: URL
        let icon: NSImage
    }

    private final class Entry {
        let application: Application?
        let expires: TimeInterval
        init(_ application: Application?) {
            self.application = application
            expires = ProcessInfo.processInfo.systemUptime + (application == nil ? 30 : 300)
        }
    }

    private let entries: NSCache<NSString, Entry> = {
        let cache = NSCache<NSString, Entry>()
        cache.countLimit = 96
        return cache
    }()
    private var waiting: [NotificationSender: [(Application?) -> Void]] = [:]
    private let applications = NotificationApplications()

    func load(for sender: NotificationSender, completion: @escaping (Application?) -> Void) {
        let key = ((sender.bundleID ?? "") + "\u{1F}" + (sender.name ?? "")) as NSString
        if let entry = entries.object(forKey: key), entry.expires > ProcessInfo.processInfo.systemUptime {
            completion(entry.application)
            return
        }
        guard waiting.count < 96, (waiting[sender]?.count ?? 0) < 32 else { completion(nil); return }
        if waiting[sender] != nil {
            waiting[sender]?.append(completion)
            return
        }
        waiting[sender] = [completion]
        Task(priority: .utility) {
            let url = await applications.resolve(sender)
            let application = url.map { Application(url: $0, icon: NSWorkspace.shared.icon(forFile: $0.path)) }
            entries.setObject(Entry(application), forKey: key)
            let callbacks = waiting.removeValue(forKey: sender) ?? []
            for callback in callbacks { callback(application) }
        }
    }
}

private actor NotificationApplications {
    private var names: [String: [URL]]?
    private var refreshAfter: TimeInterval = 0
    private static let systemNames = [
        "calendar": "com.apple.iCal", "календарь": "com.apple.iCal",
        "reminders": "com.apple.reminders", "напоминания": "com.apple.reminders",
        "messages": "com.apple.MobileSMS", "сообщения": "com.apple.MobileSMS",
        "mail": "com.apple.mail", "почта": "com.apple.mail"
    ]

    func resolve(_ sender: NotificationSender) -> URL? {
        let workspace = NSWorkspace.shared
        if let id = sender.bundleID {
            // A display name is not a substitute for an explicitly identified sender.
            return workspace.urlForApplication(withBundleIdentifier: id)
        }
        guard let name = sender.name else { return nil }
        let key = Self.key(name)
        let running = workspace.runningApplications.filter { app in
            app.localizedName.map(Self.key) == key && app.bundleURL?.pathExtension == "app"
        }
        if let id = Self.systemNames[key] { return workspace.urlForApplication(withBundleIdentifier: id) }
        if !running.isEmpty { return uniqueApplication(running.compactMap(\.bundleURL)) }
        let now = ProcessInfo.processInfo.systemUptime
        if names == nil || now >= refreshAfter {
            names = indexApplications()
            refreshAfter = now + 60
        }
        return uniqueApplication(names?[key] ?? [])
    }

    private static func key(_ name: String) -> String {
        name.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
    }

    private func uniqueApplication(_ urls: [URL]) -> URL? {
        guard let first = urls.first else { return nil }
        if urls.count == 1 { return first }
        let paths = Set(urls.map(\.standardizedFileURL))
        if paths.count == 1 { return first }
        guard let id = Bundle(url: first)?.bundleIdentifier,
              urls.allSatisfy({ Bundle(url: $0)?.bundleIdentifier == id }) else { return nil }
        return NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) ?? first
    }

    private func indexApplications() -> [String: [URL]] {
        let fm = FileManager.default
        let directories = [URL(fileURLWithPath: "/System/Applications"), URL(fileURLWithPath: "/Applications"),
                           fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true)]
        var result: [String: [URL]] = [:]
        for directory in directories {
            guard let files = fm.enumerator(at: directory, includingPropertiesForKeys: [.localizedNameKey],
                                            options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { continue }
            for case let url as URL in files {
                if files.level >= 2 { files.skipDescendants() }
                guard url.pathExtension.lowercased() == "app", let bundle = Bundle(url: url) else { continue }
                let localizedName = (try? url.resourceValues(forKeys: [.localizedNameKey]))?.localizedName
                let nameWithoutExtension = localizedName.map { $0.hasSuffix(".app") ? String($0.dropLast(4)) : $0 }
                let names = [url.deletingPathExtension().lastPathComponent, nameWithoutExtension,
                             bundle.object(forInfoDictionaryKey: "CFBundleName") as? String,
                             bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String]
                for key in Set(names.compactMap { $0 }.map(Self.key)) {
                    result[key, default: []].append(url)
                }
            }
        }
        return result
    }
}
