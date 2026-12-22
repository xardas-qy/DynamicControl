import Foundation

enum LevelControl: Sendable {
    case volume, brightness
}

enum LevelAdjustment {
    case step(Float), absolute(Float)

    func target(from current: Float) -> Float {
        switch self {
        case .step(let delta): min(1, max(0, current + delta))
        case .absolute(let value): min(1, max(0, value))
        }
    }

    var isAbsolute: Bool {
        if case .absolute = self { return true }
        return false
    }
}

struct LevelIndicator: Equatable, Sendable {
    enum Source: Sendable { case key, pointer, menu }
    var source: Source = .key
    let control: LevelControl
    let title: String
    let symbol: String
    let value: Float
    var muted = false
}

struct NotificationSender: Hashable, Sendable {
    let bundleID: String?
    let name: String?
}

struct NotchNotification: Equatable {
    let id = UUID()
    let source: String
    let symbol: String
    let title: String
    let body: String
    var sender: NotificationSender?
}

extension LevelIndicator {
    var diagnosticSummary: String { "\(control) value=\(value) muted=\(muted) icon=\(symbol)" }
}

enum NotchEvent {
    case level(LevelIndicator)
    case keyboardLayout(KeyboardLayoutChange)
    case volumeOutput(VolumeOutput)
    case notification(NotchNotification)
}

@MainActor
protocol NotchModule: AnyObject {
    func start(publish: @escaping (NotchEvent) -> Void)
    func stop()
}
