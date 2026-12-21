import AppKit

enum IndicatorDuration: String, CaseIterable {
    case short, standard, long

    var seconds: TimeInterval {
        switch self {
        case .short: 0.75
        case .standard: 1.05
        case .long: 2
        }
    }

    var title: String {
        switch self {
        case .short: "Коротко"
        case .standard: "Обычно"
        case .long: "Подольше"
        }
    }
}

enum IndicatorStyle: String, CaseIterable {
    case bar, ring

    var title: String { self == .bar ? "Полоска" : "Кольцо" }
}

struct PanelAppearance {
    var showVolumeNumber = true
    var showBrightnessNumber = true
    var duration: IndicatorDuration = .standard
    var indicatorStyle: IndicatorStyle = .bar

    init() {}

    init(defaults: UserDefaults) {
        showVolumeNumber = defaults.object(forKey: "ShowVolumeNumber") as? Bool ?? true
        showBrightnessNumber = defaults.object(forKey: "ShowBrightnessNumber") as? Bool ?? true
        duration = defaults.string(forKey: "IndicatorDuration").flatMap(IndicatorDuration.init(rawValue:)) ?? .standard
        indicatorStyle = defaults.string(forKey: "IndicatorStyle").flatMap(IndicatorStyle.init(rawValue:)) ?? .bar
    }

    func showsNumber(for control: LevelControl) -> Bool {
        switch control {
        case .volume: showVolumeNumber
        case .brightness: showBrightnessNumber
        }
    }

    func save(to defaults: UserDefaults) {
        defaults.set(showVolumeNumber, forKey: "ShowVolumeNumber")
        defaults.set(showBrightnessNumber, forKey: "ShowBrightnessNumber")
        defaults.set(duration.rawValue, forKey: "IndicatorDuration")
        defaults.set(indicatorStyle.rawValue, forKey: "IndicatorStyle")
    }
}
