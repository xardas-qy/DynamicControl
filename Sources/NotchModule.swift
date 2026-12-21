import Foundation

enum LevelControl {
    case volume, brightness
}

struct LevelIndicator: Equatable {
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
