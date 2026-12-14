// Persisted XeMenuBar preferences. Everything the settings window edits
// lives here so the menu-bar renderer, popover cards and the  timer all
// read one struct. Existing keys (apply-on-launch, preferred profile,
// details expanded) deliberately keep their historic names in AppDelegate.
import Foundation

enum StatusStyle: String, CaseIterable {
    case stacked
    case compact
    case iconsOnly
    case textOnly

    var title: String {
        switch self {
        case .stacked: return "Stacked (two lines)"
        case .compact: return "Compact (one line)"
        case .iconsOnly: return "Icons only"
        case .textOnly: return "Text only"
        }
    }
}

enum StatusMetric: String, CaseIterable {
    case cpu
    case gpu
    case gpuBusy
    case rc6
    case watts
    case temp
    case ram

    var title: String {
        switch self {
        case .cpu: return "CPU %"
        case .gpu: return "GPU MHz"
        case .gpuBusy: return "GPU busy %"
        case .rc6: return "GPU RC6 idle %"
        case .watts: return "GPU W"
        case .temp: return "Package °C"
        case .ram: return "RAM used"
        }
    }

    var symbol: String {
        switch self {
        case .cpu: return "cpu"
        case .gpu: return "display"
        case .gpuBusy: return "speedometer"
        case .rc6: return "moon.fill"
        case .watts: return "bolt.fill"
        case .temp: return "thermometer.medium"
        case .ram: return "memorychip"
        }
    }
}

enum MetricDisplayMode: String, CaseIterable {
    case percent
    case graph
    case minimal

    var title: String {
        switch self {
        case .percent: return "Percent + bar"
        case .graph: return "Graph"
        case .minimal: return "Minimal text"
        }
    }
}

struct AppSettings {
    var statusStyle: StatusStyle = .stacked
    var statusPrimary: StatusMetric = .cpu
    var statusSecondary: StatusMetric? = .gpu

    var showCpuCard = true
    var showGpuCard = true
    var showGpuTopCard = true
    var showRamCard = true
    var showTempCard = true

    var metricDisplayMode: MetricDisplayMode = .percent
    var refreshSeconds = 2
    var autoDismissSeconds = 0

    private enum Keys {
        static let statusStyle = "XeMenuBarSettings.StatusStyle"
        static let statusPrimary = "XeMenuBarSettings.StatusPrimary"
        static let statusSecondary = "XeMenuBarSettings.StatusSecondary"
        static let showCpuCard = "XeMenuBarSettings.ShowCpuCard"
        static let showGpuCard = "XeMenuBarSettings.ShowGpuCard"
        static let showGpuTopCard = "XeMenuBarSettings.ShowGpuTopCard"
        static let showRamCard = "XeMenuBarSettings.ShowRamCard"
        static let showTempCard = "XeMenuBarSettings.ShowTempCard"
        static let metricDisplayMode = "XeMenuBarSettings.MetricDisplayMode"
        static let refreshSeconds = "XeMenuBarSettings.RefreshSeconds"
        static let autoDismissSeconds = "XeMenuBarSettings.AutoDismissSeconds"
    }

    static func load(from defaults: UserDefaults = .standard) -> AppSettings {
        var s = AppSettings()
        if let raw = defaults.string(forKey: Keys.statusStyle), let v = StatusStyle(rawValue: raw) {
            s.statusStyle = v
        }
        if let raw = defaults.string(forKey: Keys.statusPrimary), let v = StatusMetric(rawValue: raw) {
            s.statusPrimary = v
        }
        if let raw = defaults.string(forKey: Keys.statusSecondary) {
            s.statusSecondary = raw == "none" ? nil : StatusMetric(rawValue: raw)
        }
        func cardDefault(_ key: String) -> Bool {
            defaults.object(forKey: key) == nil ? true : defaults.bool(forKey: key)
        }
        s.showCpuCard = cardDefault(Keys.showCpuCard)
        s.showGpuCard = cardDefault(Keys.showGpuCard)
        s.showGpuTopCard = cardDefault(Keys.showGpuTopCard)
        s.showRamCard = cardDefault(Keys.showRamCard)
        s.showTempCard = cardDefault(Keys.showTempCard)
        if let raw = defaults.string(forKey: Keys.metricDisplayMode), let v = MetricDisplayMode(rawValue: raw) {
            s.metricDisplayMode = v
        }
        let refresh = defaults.integer(forKey: Keys.refreshSeconds)
        if [1, 2, 4].contains(refresh) { s.refreshSeconds = refresh }
        let dismiss = defaults.integer(forKey: Keys.autoDismissSeconds)
        if [0, 30, 60, 120].contains(dismiss) { s.autoDismissSeconds = dismiss }
        s.normalizeCards()
        return s
    }

    func save(to defaults: UserDefaults = .standard) {
        var s = self
        s.normalizeCards()
        defaults.set(s.statusStyle.rawValue, forKey: Keys.statusStyle)
        defaults.set(s.statusPrimary.rawValue, forKey: Keys.statusPrimary)
        defaults.set(s.statusSecondary?.rawValue ?? "none", forKey: Keys.statusSecondary)
        defaults.set(s.showCpuCard, forKey: Keys.showCpuCard)
        defaults.set(s.showGpuCard, forKey: Keys.showGpuCard)
        defaults.set(s.showGpuTopCard, forKey: Keys.showGpuTopCard)
        defaults.set(s.showRamCard, forKey: Keys.showRamCard)
        defaults.set(s.showTempCard, forKey: Keys.showTempCard)
        defaults.set(s.metricDisplayMode.rawValue, forKey: Keys.metricDisplayMode)
        defaults.set(s.refreshSeconds, forKey: Keys.refreshSeconds)
        defaults.set(s.autoDismissSeconds, forKey: Keys.autoDismissSeconds)
    }

    /// The popover must always keep at least one telemetry card.
    private mutating func normalizeCards() {
        if !showCpuCard, !showGpuCard, !showGpuTopCard, !showRamCard, !showTempCard {
            showCpuCard = true
        }
    }
}
