// Settings window: three tabs (Menu Bar / Popover / Profiles).
// Every control writes through immediately via callbacks; the AppDelegate
// owns persistence and re-applies the live UI.
import Cocoa
import ServiceManagement

@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate {
    var onSettingsChanged: ((AppSettings) -> Void)?
    var onLaunchProfileChanged: ((_ applyOnLaunch: Bool, _ preferredKernelId: Int32?) -> Void)?
    var onLoginItemChanged: ((Bool) -> Void)?
    var onClose: (() -> Void)?

    private let window: NSWindow
    private let stylePopup = NSPopUpButton()
    private let primaryPopup = NSPopUpButton()
    private let secondaryPopup = NSPopUpButton()
    private let cpuCardBox = NSButton(checkboxWithTitle: "CPU card", target: nil, action: nil)
    private let gpuCardBox = NSButton(checkboxWithTitle: "GPU card", target: nil, action: nil)
    private let gpuTopCardBox = NSButton(checkboxWithTitle: "GPU TOP card", target: nil, action: nil)
    private let ramCardBox = NSButton(checkboxWithTitle: "RAM card", target: nil, action: nil)
    private let tempCardBox = NSButton(checkboxWithTitle: "Temp card", target: nil, action: nil)
    private let displayModePopup = NSPopUpButton()
    private let refreshPopup = NSPopUpButton()
    private let autoDismissPopup = NSPopUpButton()
    private let applyOnLaunchBox = NSButton(checkboxWithTitle: "Apply power profile on launch", target: nil, action: nil)
    private let preferredPopup = NSPopUpButton()
    private let loginItemBox = NSButton(checkboxWithTitle: "Open at login", target: nil, action: nil)

    private let refreshChoices = [1, 2, 4]
    private let dismissChoices = [0, 30, 60, 120]

    override init() {
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 380),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        super.init()
        window.title = "XeMenuBar Settings"
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 520, height: 360)
        window.delegate = self

        for popup in [stylePopup, primaryPopup, secondaryPopup, displayModePopup,
                      refreshPopup, autoDismissPopup, preferredPopup] {
            popup.target = self
            popup.action = #selector(controlChanged(_:))
            popup.controlSize = .regular
            popup.font = NSFont.systemFont(ofSize: 12)
        }
        stylePopup.addItems(withTitles: StatusStyle.allCases.map(\.title))
        primaryPopup.addItems(withTitles: StatusMetric.allCases.map(\.title))
        secondaryPopup.addItems(withTitles: StatusMetric.allCases.map(\.title) + ["None"])
        displayModePopup.addItems(withTitles: MetricDisplayMode.allCases.map(\.title))
        refreshPopup.addItems(withTitles: refreshChoices.map { "\($0) second\($0 == 1 ? "" : "s")" })
        autoDismissPopup.addItems(withTitles: dismissChoices.map { $0 == 0 ? "Off" : "\($0) seconds" })
        preferredPopup.addItems(withTitles: kPowerPresets.map(\.fullTitle))

        for box in [cpuCardBox, gpuCardBox, gpuTopCardBox, ramCardBox, tempCardBox, applyOnLaunchBox, loginItemBox] {
            box.target = self
            box.action = #selector(controlChanged(_:))
            box.font = NSFont.systemFont(ofSize: 12)
        }

        let tabs = NSTabView()
        tabs.translatesAutoresizingMaskIntoConstraints = false
        tabs.addTabViewItem(tabItem("Menu Bar", view: makeMenuBarTab()))
        tabs.addTabViewItem(tabItem("Popover", view: makePopoverTab()))
        tabs.addTabViewItem(tabItem("Profiles", view: makeProfilesTab()))

        guard let content = window.contentView else { return }
        content.addSubview(tabs)
        NSLayoutConstraint.activate([
            tabs.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            tabs.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            tabs.topAnchor.constraint(equalTo: content.topAnchor, constant: 10),
            tabs.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -10),
        ])
        window.center()
    }

    func present(settings: AppSettings, applyOnLaunch: Bool, preferredKernelId: Int32?, loginEnabled: Bool) {
        syncControls(settings: settings, applyOnLaunch: applyOnLaunch,
                     preferredKernelId: preferredKernelId, loginEnabled: loginEnabled)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func syncLoginItem(_ enabled: Bool) {
        loginItemBox.state = enabled ? .on : .off
    }

    // MARK: - Tabs

    private func tabItem(_ label: String, view: NSView) -> NSTabViewItem {
        let item = NSTabViewItem(identifier: label)
        item.label = label
        item.view = view
        return item
    }

    private func row(_ label: String, _ control: NSView) -> NSStackView {
        let lbl = NSTextField(labelWithString: label)
        lbl.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        lbl.widthAnchor.constraint(equalToConstant: 170).isActive = true
        let r = NSStackView(views: [lbl, control, NSView()])
        r.orientation = .horizontal
        r.alignment = .centerY
        r.spacing = 8
        return r
    }

    private func note(_ text: String) -> NSTextField {
        let l = NSTextField(labelWithString: text)
        l.font = NSFont.systemFont(ofSize: 11)
        l.textColor = .secondaryLabelColor
        // Real wrapping label: without this the field takes its one-line
        // intrinsic width, which inflates the tab and the whole window.
        l.maximumNumberOfLines = 0
        l.lineBreakMode = .byWordWrapping
        l.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        l.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return l
    }

    /// Adds a note pinned to the stack width (minus its 14 pt edge insets)
    /// so it wraps instead of stretching the window.
    private func addNote(_ text: String, to stack: NSStackView) {
        let l = note(text)
        stack.addArrangedSubview(l)
        l.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -28).isActive = true
    }

    private func addRow(_ label: String, _ control: NSView, to stack: NSStackView) {
        let r = row(label, control)
        stack.addArrangedSubview(r)
        r.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor, constant: -28).isActive = true
    }

    private func makeMenuBarTab() -> NSView {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 14, left: 14, bottom: 14, right: 14)
        addRow("Menu-bar style", stylePopup, to: stack)
        addRow("Primary metric", primaryPopup, to: stack)
        addRow("Second line (stacked)", secondaryPopup, to: stack)
        addNote("Stacked shows two lines; Compact shows only the primary metric; Icons only and Text only drop one element. Right-click the menu-bar item to reopen this window.", to: stack)
        return stack
    }

    private func makePopoverTab() -> NSView {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 14, left: 14, bottom: 14, right: 14)
        addNote("Telemetry cards (at least one stays on). GPU TOP shows an intel_gpu_top-style busy / RC6 / frequency / power summary:", to: stack)
        let boxes = NSStackView(views: [cpuCardBox, gpuCardBox, gpuTopCardBox, ramCardBox, tempCardBox])
        boxes.orientation = .horizontal
        boxes.spacing = 12
        stack.addArrangedSubview(boxes)
        // After addArrangedSubview: activating a two-view constraint before
        // the views share a hierarchy throws in AutoLayout.
        boxes.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor, constant: -28).isActive = true
        addRow("Metric display", displayModePopup, to: stack)
        addRow("Refresh every", refreshPopup, to: stack)
        addRow("Auto-dismiss popover", autoDismissPopup, to: stack)
        addNote("Percent + bar pairs each value with its bar; Graph swaps the bars for full-width sparklines; Minimal is text only. Auto-dismiss closes the popover after inactivity — clicking outside, pressing Esc, or clicking the menu-bar item again always closes it too.", to: stack)
        return stack
    }

    private func makeProfilesTab() -> NSView {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 14, left: 14, bottom: 14, right: 14)
        stack.addArrangedSubview(applyOnLaunchBox)
        addRow("Preferred profile", preferredPopup, to: stack)
        stack.addArrangedSubview(loginItemBox)
        addNote("Apply-on-launch writes the preferred profile (and its SLPC range) to the kernel sysctls at startup. The popover presets still switch profiles live at any time.", to: stack)
        return stack
    }

    // MARK: - Sync / readback

    private func syncControls(settings: AppSettings, applyOnLaunch: Bool,
                              preferredKernelId: Int32?, loginEnabled: Bool) {
        stylePopup.selectItem(at: StatusStyle.allCases.firstIndex(of: settings.statusStyle) ?? 0)
        primaryPopup.selectItem(at: StatusMetric.allCases.firstIndex(of: settings.statusPrimary) ?? 0)
        if let secondary = settings.statusSecondary,
           let idx = StatusMetric.allCases.firstIndex(of: secondary) {
            secondaryPopup.selectItem(at: idx)
        } else {
            secondaryPopup.selectItem(at: StatusMetric.allCases.count)
        }
        cpuCardBox.state = settings.showCpuCard ? .on : .off
        gpuCardBox.state = settings.showGpuCard ? .on : .off
        gpuTopCardBox.state = settings.showGpuTopCard ? .on : .off
        ramCardBox.state = settings.showRamCard ? .on : .off
        tempCardBox.state = settings.showTempCard ? .on : .off
        displayModePopup.selectItem(at: MetricDisplayMode.allCases.firstIndex(of: settings.metricDisplayMode) ?? 0)
        refreshPopup.selectItem(at: refreshChoices.firstIndex(of: settings.refreshSeconds) ?? 1)
        autoDismissPopup.selectItem(at: dismissChoices.firstIndex(of: settings.autoDismissSeconds) ?? 0)
        applyOnLaunchBox.state = applyOnLaunch ? .on : .off
        if let preferredKernelId, let preset = presetForKernelId(preferredKernelId) {
            preferredPopup.selectItem(at: preset.stopIndex)
        }
        loginItemBox.state = loginEnabled ? .on : .off
        secondaryPopup.isEnabled = settings.statusStyle == .stacked
            || settings.statusStyle == .textOnly || settings.statusStyle == .iconsOnly
    }

    static func loginItemEnabled() -> Bool {
        SMAppService.mainApp.status == .enabled
    }

    static func setLoginItem(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
        } catch {
            NSLog("XeMenuBar: login item \(enabled) failed: \(error)")
        }
    }

    @objc private func controlChanged(_ sender: AnyObject) {
        if sender === loginItemBox {
            onLoginItemChanged?(loginItemBox.state == .on)
            return
        }
        if sender === applyOnLaunchBox || sender === preferredPopup {
            let idx = preferredPopup.indexOfSelectedItem
            let kernelId: Int32? = (idx >= 0 && idx < kPowerPresets.count)
                ? kPowerPresets[idx].kernelId : nil
            onLaunchProfileChanged?(applyOnLaunchBox.state == .on, kernelId)
            return
        }
        let s = currentSettings()
        onSettingsChanged?(s)
        let stackedLike = s.statusStyle == .stacked || s.statusStyle == .textOnly || s.statusStyle == .iconsOnly
        secondaryPopup.isEnabled = stackedLike
    }

    private func currentSettings() -> AppSettings {
        var s = AppSettings.load()
        let styleIdx = stylePopup.indexOfSelectedItem
        if styleIdx >= 0, styleIdx < StatusStyle.allCases.count {
            s.statusStyle = StatusStyle.allCases[styleIdx]
        }
        let primaryIdx = primaryPopup.indexOfSelectedItem
        if primaryIdx >= 0, primaryIdx < StatusMetric.allCases.count {
            s.statusPrimary = StatusMetric.allCases[primaryIdx]
        }
        let secondaryIdx = secondaryPopup.indexOfSelectedItem
        if secondaryIdx == StatusMetric.allCases.count {
            s.statusSecondary = nil
        } else if secondaryIdx >= 0, secondaryIdx < StatusMetric.allCases.count {
            s.statusSecondary = StatusMetric.allCases[secondaryIdx]
        }
        s.showCpuCard = cpuCardBox.state == .on
        s.showGpuCard = gpuCardBox.state == .on
        s.showGpuTopCard = gpuTopCardBox.state == .on
        s.showRamCard = ramCardBox.state == .on
        s.showTempCard = tempCardBox.state == .on
        let modeIdx = displayModePopup.indexOfSelectedItem
        if modeIdx >= 0, modeIdx < MetricDisplayMode.allCases.count {
            s.metricDisplayMode = MetricDisplayMode.allCases[modeIdx]
        }
        let refreshIdx = refreshPopup.indexOfSelectedItem
        if refreshIdx >= 0, refreshIdx < refreshChoices.count {
            s.refreshSeconds = refreshChoices[refreshIdx]
        }
        let dismissIdx = autoDismissPopup.indexOfSelectedItem
        if dismissIdx >= 0, dismissIdx < dismissChoices.count {
            s.autoDismissSeconds = dismissChoices[dismissIdx]
        }
        return s
    }

    func windowWillClose(_ notification: Notification) {
        onClose?()
    }
}
