// XeMenuBar: personal menu-bar monitor & live profile switcher for XePlus on Tiger Lake G4.
// CPU/RAM from Mach, GPU watts/clock from the non-root debug.xepm.sensors
// sysctl snapshot, live profile switching via debug.xepm.profile (non-root
// CTLFLAG_ANYBODY with admin fallback for older kexts), XePlus version/flags
// from IORegistry, Metal by device enumeration, and Vulkan via MoltenVK.
import Cocoa
import IOKit
import Metal

// MARK: - debug.xepm.sensors snapshot (56 bytes, kern_xepm.hpp SensorSnapshot)

struct SensorSample {
    var flags: UInt32 = 0
    var tjMaxC: Int32 = 100
    var pkgTempC: Int32 = 0
    var coreTempC: Int32 = 0
    var energyShift: UInt32 = 0
    var pkgEnergy: UInt32 = 0
    var iaEnergy: UInt32 = 0
    var gtEnergy: UInt32 = 0
    var gtReqMhz: UInt32 = 0
    var gtActMhz: UInt32 = 0
    var tsNs: UInt64 = 0
}

func readSensorData() -> Data? {
    var size = 56
    var buf = [UInt8](repeating: 0, count: 56)
    let rc = buf.withUnsafeMutableBufferPointer { ptr -> Int32 in
        sysctlbyname("debug.xepm.sensors", ptr.baseAddress, &size, nil, 0)
    }
    guard rc == 0, size == 56 else { return nil }
    return Data(buf)
}

func decodeSensor(_ data: Data) -> SensorSample {
    func u32(_ off: Int) -> UInt32 { data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: off, as: UInt32.self) } }
    func i32(_ off: Int) -> Int32 { data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: off, as: Int32.self) } }
    func u64(_ off: Int) -> UInt64 { data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: off, as: UInt64.self) } }
    var s = SensorSample()
    s.flags = u32(4)
    s.tjMaxC = i32(8)
    s.pkgTempC = i32(12)
    s.coreTempC = i32(16)
    s.energyShift = u32(20)
    s.pkgEnergy = u32(24)
    s.iaEnergy = u32(28)
    s.gtEnergy = u32(32)
    s.gtReqMhz = u32(36)
    s.gtActMhz = u32(44)
    s.tsNs = u64(48)
    return s
}

// MARK: - CPU / RAM from Mach

struct CpuTicks { var idle: UInt64 = 0; var total: UInt64 = 0 }

func readCpuTicks() -> CpuTicks? {
    var numCPUs: natural_t = 0
    var info: processor_info_array_t?
    var numInfo: mach_msg_type_number_t = 0
    let kr = host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO, &numCPUs, &info, &numInfo)
    guard kr == KERN_SUCCESS, let info else { return nil }
    defer {
        let bytes = vm_size_t(numInfo) * vm_size_t(MemoryLayout<integer_t>.size)
        vm_deallocate(mach_task_self_, vm_address_t(bitPattern: info), bytes)
    }
    var t = CpuTicks()
    // Stride comes from the kernel's own count. This kernel reports 4
    // states per CPU (user/system/idle/nice, idle at index 2, verified
    // against top); the classic 5-state layout puts idle at index 3.
    let per = Int(numCPUs) > 0 ? Int(numInfo) / Int(numCPUs) : 0
    guard per >= 4 else { return nil }
    let idleIndex = per == 4 ? 2 : 3
    for cpu in 0..<Int(numCPUs) {
        let b = cpu * per
        for i in 0..<per {
            let v = UInt64(UInt32(bitPattern: info[b + i]))
            t.total += v
            if i == idleIndex { t.idle += v }
        }
    }
    return t
}

func readRam() -> (usedBytes: Double, totalBytes: Double)? {
    var stats = vm_statistics64_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
    let kr: kern_return_t = withUnsafeMutablePointer(to: &stats) { ptr in
        ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { raw in
            host_statistics64(mach_host_self(), HOST_VM_INFO64, raw, &count)
        }
    }
    guard kr == KERN_SUCCESS else { return nil }
    var totalInt = 0
    var size = MemoryLayout<Int>.size
    guard sysctlbyname("hw.memsize", &totalInt, &size, nil, 0) == 0, totalInt > 0 else { return nil }
    let total = Double(totalInt)
    let freeBytes = Double(stats.free_count + stats.speculative_count) * Double(vm_kernel_page_size)
    return (max(total - freeBytes, 0), total)
}

// MARK: - XePlus sysctl / IORegistry helpers

func cfStringValue(_ ref: CFTypeRef?) -> String? {
    guard let ref else { return nil }
    let tid = CFGetTypeID(ref)
    if tid == CFBooleanGetTypeID() { return (ref as! NSNumber).boolValue ? "Yes" : "No" }
    if tid == CFStringGetTypeID() { return (ref as! CFString) as String }
    if tid == CFNumberGetTypeID() { return (ref as! NSNumber).stringValue }
    return nil
}

func registryProperty(_ entry: io_registry_entry_t, _ key: String) -> String? {
    guard let cfUnmanaged = IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0) else { return nil }
    let cf = cfUnmanaged.takeRetainedValue()
    return cfStringValue(cf)
}

func xePlusService() -> io_service_t {
    let byPath = IORegistryEntryFromPath(kIOMainPortDefault, "IOService:/IOResources/XePlus")
    if byPath != IO_OBJECT_NULL { return byPath }
    for name in ["XePlus", "com.tsuchinaka.XePlus"] {
        let matching = IOServiceMatching(name)
        let service = IOServiceGetMatchingService(kIOMainPortDefault, matching)
        if service != IO_OBJECT_NULL { return service }
    }
    return IO_OBJECT_NULL
}

func loadedXePlusVersionViaKmutil() -> String? {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/kmutil")
    process.arguments = ["showloaded"]
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = Pipe()
    guard (try? process.run()) != nil else { return nil }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard let text = String(data: data, encoding: .utf8) else { return nil }
    for line in text.split(separator: "\n") where line.contains("com.tsuchinaka.XePlus") {
        if let open = line.firstIndex(of: "("), let close = line.lastIndex(of: ")"), open < close {
            return String(line[line.index(after: open)..<close])
        }
    }
    return nil
}

func xePlusInfo() -> (version: String, flags: [String: String]) {
    var version = "not loaded"
    var flags: [String: String] = [:]
    let keys = ["TGLNoCCSReady", "TGLAutoHostSchedReady", "TGLResetDomainPollReady",
                "TGLGSYNCDisableReady", "TGLFenceKickReady",
                "TGLHostRPSReady", "TGLG4B0WorkaroundsReady", "TGLUnifiedMemReady"]
    let service = xePlusService()
    if service != IO_OBJECT_NULL {
        defer { IOObjectRelease(service) }
        if let v = registryProperty(service, "CFBundleVersion") { version = v }
    }
    let root = IORegistryGetRootEntry(kIOMainPortDefault)
    if root != IO_OBJECT_NULL {
        defer { IOObjectRelease(root) }
        for key in keys { flags[key] = registryProperty(root, key) ?? "?" }
    }
    return (version, flags)
}

func readSysctlInt32(_ name: String) -> Int32? {
    var val: Int32 = 0
    var size = MemoryLayout<Int32>.size
    guard sysctlbyname(name, &val, &size, nil, 0) == 0 else { return nil }
    return val
}

func writeSysctlInt32(_ name: String, _ value: Int32) -> Int32 {
    var val = value
    if sysctlbyname(name, nil, nil, &val, MemoryLayout<Int32>.size) == 0 {
        return 0
    }
    return errno
}

func applyProfileWithAdminFallback(_ profileId: Int32) -> Bool {
    let cmd = "/usr/sbin/sysctl -w debug.xepm.profile=\(profileId)"
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    process.arguments = ["-e", "do shell script \"\(cmd)\" with administrator privileges"]
    process.standardOutput = Pipe()
    process.standardError = Pipe()
    guard (try? process.run()) != nil else { return false }
    process.waitUntilExit()
    return process.terminationStatus == 0
}

// Ordered left-to-right from lowest power/noise to highest performance.
struct PowerPreset {
    let stopIndex: Int
    let kernelId: Int32
    let shortTitle: String
    let fullTitle: String
    let summary: String
    let tint: NSColor
}

let kPowerPresets: [PowerPreset] = [
    PowerPreset(stopIndex: 0, kernelId: 2, shortTitle: "Quiet", fullTitle: "Quiet",
                summary: "15W · 750 MHz cap · EPP 192", tint: .systemTeal),
    PowerPreset(stopIndex: 1, kernelId: 0, shortTitle: "Balanced", fullTitle: "Balanced",
                summary: "28W · Stock HostRPS · PP0 4 / PP1 28", tint: .systemBlue),
    PowerPreset(stopIndex: 2, kernelId: 3, shortTitle: "GPU", fullTitle: "GPU Focus",
                summary: "28W · iGPU Priority · PP0 2 / PP1 31", tint: .systemPurple),
    PowerPreset(stopIndex: 3, kernelId: 1, shortTitle: "Perf", fullTitle: "Performance",
                summary: "28W · Full Boost · EPP 64", tint: .systemOrange),
]

func presetForKernelId(_ id: Int32) -> PowerPreset? {
    kPowerPresets.first(where: { $0.kernelId == id })
}

// MARK: - Vulkan probe (enumerate only, no instance creation)

final class VulkanProbe {
    private typealias EnumFn = @convention(c) (UnsafeMutablePointer<UInt32>) -> Int32
    private var enumFn: EnumFn?
    private(set) var source = ""
    private(set) var available = false

    init() {
        guard let path = Self.findMoltenVK() else { return }
        guard let handle = dlopen(path, RTLD_NOW) else { return }
        guard let sym = dlsym(handle, "vk_icdGetInstanceProcAddr") else { return }
        typealias GetProc = @convention(c) (OpaquePointer?, UnsafePointer<CChar>) -> OpaquePointer?
        let getProc = unsafeBitCast(sym, to: GetProc.self)
        guard let addr = getProc(nil, "vkEnumerateInstanceVersion") else { return }
        enumFn = unsafeBitCast(addr, to: EnumFn.self)
        source = Self.sourceLabel(path)
        available = true
    }

    func apiVersion() -> String? {
        guard let enumFn else { return nil }
        var api: UInt32 = 0
        guard enumFn(&api) == 0, api != 0 else { return nil }
        return "\(api >> 22).\((api >> 12) & 0x3ff).\(api & 0xfff)"
    }

    private static func findMoltenVK() -> String? {
        if let env = ProcessInfo.processInfo.environment["XE_VULKAN_LIB"],
           FileManager.default.fileExists(atPath: env) { return env }
        let direct = "/usr/local/lib/libMoltenVK.dylib"
        if FileManager.default.fileExists(atPath: direct) { return direct }
        guard let apps = try? FileManager.default.contentsOfDirectory(atPath: "/Applications") else { return nil }
        for app in apps.sorted() where app.hasSuffix(".app") {
            let p = "/Applications/\(app)/Contents/Frameworks/libMoltenVK.dylib"
            if FileManager.default.fileExists(atPath: p) { return p }
        }
        return nil
    }

    private static func sourceLabel(_ path: String) -> String {
        let parts = path.split(separator: "/")
        if let idx = parts.firstIndex(where: { $0.hasSuffix(".app") }) {
            return String(parts[idx]).replacingOccurrences(of: ".app", with: "")
        }
        return "system"
    }
}

// MARK: - Lightweight adaptive UI components

final class CardView: NSView {
    override var wantsUpdateLayer: Bool { true }

    init(cornerRadius: CGFloat = 10) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = cornerRadius
        layer?.borderWidth = 0.5
    }

    required init?(coder: NSCoder) { fatalError() }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.controlBackgroundColor.withAlphaComponent(0.55).cgColor
            layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.45).cgColor
        }
    }
}

final class PillBadgeView: NSView {
    let label = NSTextField(labelWithString: "")
    var tintColor: NSColor = .systemGreen { didSet { needsDisplay = true; updateLayer() } }
    override var wantsUpdateLayer: Bool { true }

    init(text: String, tint: NSColor) {
        self.tintColor = tint
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 6
        label.stringValue = text
        label.font = NSFont.systemFont(ofSize: 10.5, weight: .semibold)
        label.alignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 7),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -7),
            label.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = tintColor.withAlphaComponent(0.16).cgColor
            label.textColor = tintColor
        }
    }

    func set(text: String, tint: NSColor) {
        label.stringValue = text
        tintColor = tint
    }
}

final class MetricBarView: NSView {
    private let fillLayer = CALayer()
    private var fraction: CGFloat = 0
    private var barColor: NSColor = .systemBlue
    override var wantsUpdateLayer: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 2.5
        layer?.masksToBounds = true
        fillLayer.cornerRadius = 2.5
        layer?.addSublayer(fillLayer)
        heightAnchor.constraint(equalToConstant: 5).isActive = true
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let w = bounds.width * min(max(fraction, 0), 1)
        fillLayer.frame = CGRect(x: 0, y: 0, width: w, height: bounds.height)
        CATransaction.commit()
    }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.10).cgColor
            fillLayer.backgroundColor = barColor.cgColor
        }
    }

    func setProgress(_ value: Double, color: NSColor) {
        fraction = CGFloat(min(max(value, 0), 1))
        barColor = color
        needsLayout = true
        updateLayer()
    }
}

final class FlagChipView: NSView {
    private let dotLayer = CALayer()
    private let textLabel = NSTextField(labelWithString: "")
    private var ready = false
    override var wantsUpdateLayer: Bool { true }

    init(title: String) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 5
        dotLayer.cornerRadius = 2.5
        layer?.addSublayer(dotLayer)

        textLabel.stringValue = title
        textLabel.font = NSFont.monospacedSystemFont(ofSize: 9.5, weight: .medium)
        textLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(textLabel)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 19),
            textLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 13),
            textLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -5),
            textLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dotLayer.frame = CGRect(x: 5, y: (bounds.height - 5) / 2, width: 5, height: 5)
        CATransaction.commit()
    }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            if ready {
                layer?.backgroundColor = NSColor.systemGreen.withAlphaComponent(0.13).cgColor
                dotLayer.backgroundColor = NSColor.systemGreen.cgColor
                textLabel.textColor = .labelColor
            } else {
                layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.06).cgColor
                dotLayer.backgroundColor = NSColor.tertiaryLabelColor.cgColor
                textLabel.textColor = .secondaryLabelColor
            }
        }
    }

    func setReady(_ isReady: Bool) {
        ready = isReady
        updateLayer()
    }
}

func renderStatusBarImage(cpu: String, gpuMhz: UInt32?) -> NSImage {
    let font = NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .semibold)
    let attrs: [NSAttributedString.Key: Any] = [
        .font: font,
        .foregroundColor: NSColor.black,
    ]
    let cpuStr = NSAttributedString(string: cpu, attributes: attrs)
    let gpuText = gpuMhz.map { "\($0) MHz" } ?? "— MHz"
    let gpuStr = NSAttributedString(string: gpuText, attributes: attrs)

    let textWidth = max(cpuStr.size().width, gpuStr.size().width)
    let leftPad: CGFloat = 4
    let iconColW: CGFloat = 11
    let gap: CGFloat = 3.5
    let rightPad: CGFloat = 4
    let width = max(66, ceil(leftPad + iconColW + gap + textWidth + rightPad))
    let height: CGFloat = 22

    let img = NSImage(size: NSSize(width: width, height: height), flipped: true) { _ in
        let symCfg = NSImage.SymbolConfiguration(pointSize: 8.5, weight: .semibold)
        func drawIcon(_ name: String, in rect: NSRect) {
            guard let base = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
                .withSymbolConfiguration(symCfg) else { return }
            // Render solid black pixels so AppKit's template compositor tints cleanly in Light & Dark Mode.
            let tinted = NSImage(size: base.size, flipped: false) { r in
                base.draw(in: r)
                NSColor.black.set()
                r.fill(using: .sourceAtop)
                return true
            }
            let aspect = base.size.height > 0 ? base.size.width / base.size.height : 1.0
            let drawH = min(rect.height, 9.5)
            let drawW = min(rect.width, drawH * aspect)
            let dest = NSRect(
                x: rect.midX - drawW / 2.0,
                y: rect.midY - drawH / 2.0,
                width: drawW,
                height: drawH
            )
            tinted.draw(in: dest, from: .zero, operation: .sourceOver, fraction: 1.0, respectFlipped: true, hints: nil)
        }

        let topIconRect = NSRect(x: leftPad, y: 1.5, width: iconColW, height: 9.5)
        let botIconRect = NSRect(x: leftPad, y: 11.0, width: iconColW, height: 9.5)
        drawIcon("cpu", in: topIconRect)
        drawIcon("display", in: botIconRect)

        let textX = leftPad + iconColW + gap
        cpuStr.draw(at: NSPoint(x: textX, y: 0.5))
        gpuStr.draw(at: NSPoint(x: textX, y: 10.0))
        return true
    }
    img.isTemplate = true
    return img
}

// MARK: - App

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private enum PrefKeys {
        static let applyOnLaunch = "XeMenuBarApplyProfileOnLaunch"
        static let preferredProfileId = "XeMenuBarPreferredProfileId"
    }

    private var statusItem: NSStatusItem!
    private var popover: NSPopover!
    private var timer: Timer?

    // Telemetry card views
    private var versionBadge: PillBadgeView!
    private var cpuValueLabel: NSTextField!
    private var cpuSubLabel: NSTextField!
    private var cpuBar: MetricBarView!

    private var gpuValueLabel: NSTextField!
    private var gpuSubLabel: NSTextField!
    private var gpuBar: MetricBarView!

    private var ramValueLabel: NSTextField!
    private var ramSubLabel: NSTextField!
    private var ramBar: MetricBarView!

    private var tempValueLabel: NSTextField!
    private var tempSubLabel: NSTextField!
    private var tempBar: MetricBarView!

    // Profile slider views
    private var profileBadge: PillBadgeView!
    private var profileSpecLabel: NSTextField!
    private var profileSlider: NSSlider!
    private var presetButtons: [NSButton] = []
    private var launchToggle: NSButton!
    private var profileStatusLabel: NSTextField!

    // Stack & flags views
    private var metalLabel: NSTextField!
    private var vulkanLabel: NSTextField!
    private var flagChips: [String: FlagChipView] = [:]
    private var footerStatusLabel: NSTextField!

    private var prevTicks: CpuTicks?
    private var prevSensor: SensorSample?
    private var lastCpuText = "—"
    private var lastCpuPct = 0.0
    private var lastCpuCalc = Date.distantPast
    private let vulkan = VulkanProbe()
    private let metalDevice = MTLCreateSystemDefaultDevice()
    private static var cachedXePlusVersion: String?
    private var cachedStaticLoaded = false
    private var applyingProfile = false

    private static let flagShortNames: [(key: String, short: String)] = [
        ("TGLNoCCSReady", "NoCCS"),
        ("TGLAutoHostSchedReady", "Auto"),
        ("TGLResetDomainPollReady", "Reset"),
        ("TGLGSYNCDisableReady", "GSYNC"),
        ("TGLFenceKickReady", "Fence"),
        ("TGLHostRPSReady", "HostRPS"),
        ("TGLG4B0WorkaroundsReady", "B0"),
        ("TGLUnifiedMemReady", "Unified"),
    ]

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.prohibited)
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.title = ""
            button.imagePosition = .imageOnly
            button.image = renderStatusBarImage(cpu: "—%", gpuMhz: nil)
            button.action = #selector(togglePopover)
            button.target = self
        }
        popover = NSPopover()
        popover.contentViewController = makeContent()
        popover.behavior = .transient

        applySavedProfileOnLaunchIfEnabled()
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    private func applySavedProfileOnLaunchIfEnabled() {
        let defaults = UserDefaults.standard
        guard defaults.bool(forKey: PrefKeys.applyOnLaunch) else { return }
        let saved = Int32(defaults.integer(forKey: PrefKeys.preferredProfileId))
        guard presetForKernelId(saved) != nil else { return }
        if readSysctlInt32("debug.xepm.profile") != saved {
            // Silent attempt only at launch: works passwordless once CTLFLAG_ANYBODY kext boots.
            _ = writeSysctlInt32("debug.xepm.profile", saved)
        }
    }

    private func makeIconBadge(_ symbol: String, tint: NSColor) -> NSView {
        let box = NSView()
        box.wantsLayer = true
        box.layer?.cornerRadius = 7
        box.layer?.backgroundColor = tint.withAlphaComponent(0.16).cgColor
        let iv = NSImageView()
        if let img = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) {
            iv.image = img
            iv.contentTintColor = tint
            iv.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
        }
        iv.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(iv)
        NSLayoutConstraint.activate([
            box.widthAnchor.constraint(equalToConstant: 28),
            box.heightAnchor.constraint(equalToConstant: 28),
            iv.centerXAnchor.constraint(equalTo: box.centerXAnchor),
            iv.centerYAnchor.constraint(equalTo: box.centerYAnchor),
        ])
        return box
    }

    private func makeMetricCard(icon: String, tint: NSColor, title: String)
        -> (card: CardView, value: NSTextField, sub: NSTextField, bar: MetricBarView) {
        let card = CardView(cornerRadius: 10)
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false

        let topRow = NSStackView()
        topRow.orientation = .horizontal
        topRow.spacing = 5
        topRow.alignment = .centerY
        let iconView = NSImageView()
        if let img = NSImage(systemSymbolName: icon, accessibilityDescription: nil) {
            iconView.image = img
            iconView.contentTintColor = tint
            iconView.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
        }
        let titleLbl = NSTextField(labelWithString: title)
        titleLbl.font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        titleLbl.textColor = .secondaryLabelColor
        topRow.addArrangedSubview(iconView)
        topRow.addArrangedSubview(titleLbl)

        let valueLbl = NSTextField(labelWithString: "—")
        valueLbl.font = NSFont.monospacedDigitSystemFont(ofSize: 14, weight: .semibold)
        valueLbl.lineBreakMode = .byTruncatingTail

        let bar = MetricBarView(frame: .zero)
        let subLbl = NSTextField(labelWithString: "—")
        subLbl.font = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular)
        subLbl.textColor = .secondaryLabelColor
        subLbl.lineBreakMode = .byTruncatingTail

        stack.addArrangedSubview(topRow)
        stack.addArrangedSubview(valueLbl)
        stack.addArrangedSubview(bar)
        stack.addArrangedSubview(subLbl)

        card.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 10),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -10),
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 8),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -8),
            bar.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])
        return (card, valueLbl, subLbl, bar)
    }

    private func makeProfileCard() -> CardView {
        let card = CardView(cornerRadius: 10)
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false

        // Header row
        let head = NSStackView()
        head.orientation = .horizontal
        head.alignment = .centerY
        head.spacing = 6
        let bolt = NSImageView()
        if let img = NSImage(systemSymbolName: "bolt.fill", accessibilityDescription: nil) {
            bolt.image = img
            bolt.contentTintColor = .systemOrange
            bolt.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 11.5, weight: .semibold)
        }
        let titleLbl = NSTextField(labelWithString: "Power Profile")
        titleLbl.font = NSFont.systemFont(ofSize: 11.5, weight: .semibold)

        profileBadge = PillBadgeView(text: "Balanced", tint: .systemBlue)
        head.addArrangedSubview(bolt)
        head.addArrangedSubview(titleLbl)
        head.addArrangedSubview(NSView())
        head.addArrangedSubview(profileBadge)

        profileSpecLabel = NSTextField(labelWithString: "28W · Stock HostRPS")
        profileSpecLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
        profileSpecLabel.textColor = .secondaryLabelColor

        // 4-stop stepped NSSlider
        profileSlider = NSSlider(value: 1, minValue: 0, maxValue: 3, target: self, action: #selector(sliderChanged(_:)))
        profileSlider.numberOfTickMarks = 4
        profileSlider.allowsTickMarkValuesOnly = true
        profileSlider.tickMarkPosition = .below
        profileSlider.isContinuous = false
        profileSlider.controlSize = .regular

        // Clickable stop buttons aligned under ticks
        let ticksRow = NSStackView()
        ticksRow.orientation = .horizontal
        ticksRow.distribution = .fillEqually
        ticksRow.spacing = 4
        presetButtons.removeAll()
        for preset in kPowerPresets {
            let btn = NSButton(title: preset.shortTitle, target: self, action: #selector(presetLabelClicked(_:)))
            btn.tag = preset.stopIndex
            btn.isBordered = false
            btn.font = NSFont.systemFont(ofSize: 10.5, weight: .medium)
            btn.alignment = preset.stopIndex == 0 ? .left : (preset.stopIndex == 3 ? .right : .center)
            presetButtons.append(btn)
            ticksRow.addArrangedSubview(btn)
        }

        // Launch persistence & status row
        let bottomRow = NSStackView()
        bottomRow.orientation = .horizontal
        bottomRow.alignment = .centerY
        bottomRow.spacing = 6
        launchToggle = NSButton(checkboxWithTitle: "Apply on launch", target: self, action: #selector(launchToggleChanged(_:)))
        launchToggle.controlSize = .small
        launchToggle.font = NSFont.systemFont(ofSize: 10.5)
        launchToggle.state = UserDefaults.standard.bool(forKey: PrefKeys.applyOnLaunch) ? .on : .off

        profileStatusLabel = NSTextField(labelWithString: "")
        profileStatusLabel.font = NSFont.systemFont(ofSize: 10)
        profileStatusLabel.textColor = .secondaryLabelColor
        profileStatusLabel.alignment = .right
        profileStatusLabel.lineBreakMode = .byTruncatingMiddle

        bottomRow.addArrangedSubview(launchToggle)
        bottomRow.addArrangedSubview(NSView())
        bottomRow.addArrangedSubview(profileStatusLabel)

        stack.addArrangedSubview(head)
        stack.addArrangedSubview(profileSpecLabel)
        stack.addArrangedSubview(profileSlider)
        stack.addArrangedSubview(ticksRow)
        stack.addArrangedSubview(bottomRow)

        card.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -12),
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 9),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -9),
            head.widthAnchor.constraint(equalTo: stack.widthAnchor),
            profileSlider.widthAnchor.constraint(equalTo: stack.widthAnchor),
            ticksRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            bottomRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])
        return card
    }

    private func makeStackAndFlagsCard() -> CardView {
        let card = CardView(cornerRadius: 10)
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 5
        stack.translatesAutoresizingMaskIntoConstraints = false

        metalLabel = NSTextField(labelWithString: "Metal: —")
        metalLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
        metalLabel.lineBreakMode = .byTruncatingTail

        vulkanLabel = NSTextField(labelWithString: "Vulkan: —")
        vulkanLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
        vulkanLabel.lineBreakMode = .byTruncatingTail

        // 2x4 grid of readiness flag chips
        let grid = NSStackView()
        grid.orientation = .vertical
        grid.spacing = 4
        let row1 = NSStackView()
        row1.orientation = .horizontal
        row1.spacing = 5
        row1.distribution = .fillEqually
        let row2 = NSStackView()
        row2.orientation = .horizontal
        row2.spacing = 5
        row2.distribution = .fillEqually

        flagChips.removeAll()
        for (idx, item) in Self.flagShortNames.enumerated() {
            let chip = FlagChipView(title: item.short)
            flagChips[item.key] = chip
            if idx < 4 { row1.addArrangedSubview(chip) }
            else { row2.addArrangedSubview(chip) }
        }
        grid.addArrangedSubview(row1)
        grid.addArrangedSubview(row2)

        stack.addArrangedSubview(metalLabel)
        stack.addArrangedSubview(vulkanLabel)
        stack.addArrangedSubview(grid)

        card.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 11),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -11),
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 8),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -9),
            grid.widthAnchor.constraint(equalTo: stack.widthAnchor),
            row1.widthAnchor.constraint(equalTo: grid.widthAnchor),
            row2.widthAnchor.constraint(equalTo: grid.widthAnchor),
        ])
        return card
    }

    private func makeContent() -> NSViewController {
        let vc = NSViewController()
        let root = NSStackView()
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 9
        root.edgeInsets = NSEdgeInsets(top: 13, left: 14, bottom: 11, right: 14)

        // Header
        let header = NSStackView()
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = 9

        let badgeIcon = makeIconBadge("gauge.with.dots.needle.67percent", tint: .systemBlue)
        let titleCol = NSStackView()
        titleCol.orientation = .vertical
        titleCol.alignment = .leading
        titleCol.spacing = 1
        let title = NSTextField(labelWithString: "XePlus Monitor")
        title.font = NSFont.boldSystemFont(ofSize: 13.5)
        let subtitle = NSTextField(labelWithString: "Tiger Lake UHD G4 · 8086:9A78")
        subtitle.font = NSFont.systemFont(ofSize: 10.5)
        subtitle.textColor = .secondaryLabelColor
        titleCol.addArrangedSubview(title)
        titleCol.addArrangedSubview(subtitle)

        versionBadge = PillBadgeView(text: "XePlus", tint: .systemGreen)
        header.addArrangedSubview(badgeIcon)
        header.addArrangedSubview(titleCol)
        header.addArrangedSubview(NSView())
        header.addArrangedSubview(versionBadge)

        // 2x2 Telemetry grid
        let cpuM = makeMetricCard(icon: "cpu", tint: .systemBlue, title: "CPU")
        cpuValueLabel = cpuM.value; cpuSubLabel = cpuM.sub; cpuBar = cpuM.bar
        let gpuM = makeMetricCard(icon: "display", tint: .systemPurple, title: "iGPU GT")
        gpuValueLabel = gpuM.value; gpuSubLabel = gpuM.sub; gpuBar = gpuM.bar

        let gridTop = NSStackView(views: [cpuM.card, gpuM.card])
        gridTop.orientation = .horizontal
        gridTop.spacing = 8
        gridTop.distribution = .fillEqually

        let ramM = makeMetricCard(icon: "memorychip", tint: .systemTeal, title: "Memory")
        ramValueLabel = ramM.value; ramSubLabel = ramM.sub; ramBar = ramM.bar
        let tempM = makeMetricCard(icon: "thermometer.medium", tint: .systemOrange, title: "Thermals")
        tempValueLabel = tempM.value; tempSubLabel = tempM.sub; tempBar = tempM.bar

        let gridMid = NSStackView(views: [ramM.card, tempM.card])
        gridMid.orientation = .horizontal
        gridMid.spacing = 8
        gridMid.distribution = .fillEqually

        let profileCard = makeProfileCard()
        let stackCard = makeStackAndFlagsCard()

        // Footer
        let footer = NSStackView()
        footer.orientation = .horizontal
        footer.alignment = .centerY
        footer.spacing = 8
        footerStatusLabel = NSTextField(labelWithString: "2s refresh")
        footerStatusLabel.font = NSFont.systemFont(ofSize: 10)
        footerStatusLabel.textColor = .tertiaryLabelColor

        let refreshBtn = NSButton(title: "", target: self, action: #selector(manualRefresh))
        if let img = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: "Refresh") {
            refreshBtn.image = img
        }
        refreshBtn.bezelStyle = .rounded
        refreshBtn.controlSize = .small

        let quitBtn = NSButton(title: "Quit", target: self, action: #selector(quitApp))
        quitBtn.bezelStyle = .rounded
        quitBtn.controlSize = .small
        quitBtn.font = NSFont.systemFont(ofSize: 11)

        footer.addArrangedSubview(footerStatusLabel)
        footer.addArrangedSubview(NSView())
        footer.addArrangedSubview(refreshBtn)
        footer.addArrangedSubview(quitBtn)

        root.addArrangedSubview(header)
        root.addArrangedSubview(gridTop)
        root.addArrangedSubview(gridMid)
        root.addArrangedSubview(profileCard)
        root.addArrangedSubview(stackCard)
        root.addArrangedSubview(footer)

        let contentW: CGFloat = 352
        NSLayoutConstraint.activate([
            root.widthAnchor.constraint(equalToConstant: 380),
            header.widthAnchor.constraint(equalToConstant: contentW),
            gridTop.widthAnchor.constraint(equalToConstant: contentW),
            gridMid.widthAnchor.constraint(equalToConstant: contentW),
            profileCard.widthAnchor.constraint(equalToConstant: contentW),
            stackCard.widthAnchor.constraint(equalToConstant: contentW),
            footer.widthAnchor.constraint(equalToConstant: contentW),
        ])

        vc.view = root
        return vc
    }

    // MARK: - Actions

    @objc private func togglePopover() {
        guard let button = statusItem.button else { return }
        if popover.isShown { popover.performClose(nil) }
        else {
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            refresh(forceDetails: true)
        }
    }

    @objc private func manualRefresh() { refresh(forceDetails: true) }
    @objc private func quitApp() { NSApp.terminate(nil) }

    @objc private func launchToggleChanged(_ sender: NSButton) {
        let enabled = sender.state == .on
        UserDefaults.standard.set(enabled, forKey: PrefKeys.applyOnLaunch)
        if enabled, let prof = readSysctlInt32("debug.xepm.profile"), presetForKernelId(prof) != nil {
            UserDefaults.standard.set(Int(prof), forKey: PrefKeys.preferredProfileId)
        }
        syncProfileRow()
    }

    @objc private func presetLabelClicked(_ sender: NSButton) {
        let idx = min(max(sender.tag, 0), kPowerPresets.count - 1)
        profileSlider.integerValue = idx
        selectPreset(kPowerPresets[idx])
    }

    @objc private func sliderChanged(_ sender: NSSlider) {
        let idx = min(max(Int(sender.integerValue), 0), kPowerPresets.count - 1)
        selectPreset(kPowerPresets[idx])
    }

    private func selectPreset(_ preset: PowerPreset) {
        guard !applyingProfile else { return }
        applyingProfile = true
        profileStatusLabel.stringValue = "Applying…"

        let err = writeSysctlInt32("debug.xepm.profile", preset.kernelId)
        if err == 0 {
            UserDefaults.standard.set(Int(preset.kernelId), forKey: PrefKeys.preferredProfileId)
            profileStatusLabel.stringValue = ""
            applyingProfile = false
            refresh(forceDetails: true)
            return
        }

        if err == EPERM {
            // Current booted kext does not yet expose CTLFLAG_ANYBODY; fall back cleanly to macOS admin auth.
            popover.behavior = .applicationDefined
            let targetId = preset.kernelId
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let ok = applyProfileWithAdminFallback(targetId)
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.popover.behavior = .transient
                    self.applyingProfile = false
                    if ok {
                        UserDefaults.standard.set(Int(targetId), forKey: PrefKeys.preferredProfileId)
                        self.profileStatusLabel.stringValue = "Applied via admin"
                    } else {
                        self.profileStatusLabel.stringValue = "Canceled"
                    }
                    self.refresh(forceDetails: true)
                }
            }
            return
        }

        applyingProfile = false
        profileStatusLabel.stringValue = "err \(err)"
        syncProfileRow()
    }

    // MARK: - Refresh

    private func loadStaticRowsOnce() {
        guard !cachedStaticLoaded else { return }
        cachedStaticLoaded = true
        let info = xePlusInfo()
        if Self.cachedXePlusVersion == nil { Self.cachedXePlusVersion = loadedXePlusVersionViaKmutil() }
        let ver = Self.cachedXePlusVersion ?? info.version
        if ver == "not loaded" {
            versionBadge.set(text: "Not Loaded", tint: .systemOrange)
        } else {
            versionBadge.set(text: "v\(ver)", tint: .systemGreen)
        }

        for item in Self.flagShortNames {
            flagChips[item.key]?.setReady(info.flags[item.key] == "Yes")
        }
        if let device = metalDevice {
            metalLabel.stringValue = "Metal: \(device.name) · \(device.recommendedMaxWorkingSetSize / 1048576) MB"
        } else {
            metalLabel.stringValue = "Metal: no device"
        }
        if vulkan.available, let api = vulkan.apiVersion() {
            vulkanLabel.stringValue = "Vulkan: \(api) · MoltenVK (\(vulkan.source))"
        } else {
            vulkanLabel.stringValue = vulkan.available ? "Vulkan: enumerate failed" : "Vulkan: no MoltenVK"
        }
    }

    private func syncProfileRow() {
        guard !applyingProfile else { return }
        guard let prof = readSysctlInt32("debug.xepm.profile") else {
            profileBadge.set(text: "Unavailable", tint: .secondaryLabelColor)
            profileSpecLabel.stringValue = "debug.xepm.profile not active"
            profileSlider.isEnabled = false
            return
        }
        profileSlider.isEnabled = true

        if let preset = presetForKernelId(prof) {
            profileSlider.integerValue = preset.stopIndex
            profileBadge.set(text: preset.fullTitle, tint: preset.tint)
            profileSpecLabel.stringValue = preset.summary
            for btn in presetButtons {
                let active = btn.tag == preset.stopIndex
                btn.font = NSFont.systemFont(ofSize: 10.5, weight: active ? .bold : .regular)
                btn.contentTintColor = active ? preset.tint : .secondaryLabelColor
            }
            if UserDefaults.standard.bool(forKey: PrefKeys.applyOnLaunch) {
                footerStatusLabel.stringValue = "Launch: \(preset.shortTitle) · 2s refresh"
            } else {
                footerStatusLabel.stringValue = "2s refresh"
            }
        } else {
            profileBadge.set(text: "Custom", tint: .systemIndigo)
            let pl1 = readSysctlInt32("debug.xepm.pl1_mw") ?? 0
            let epp = readSysctlInt32("debug.xepm.epp") ?? -1
            profileSpecLabel.stringValue = "Manual override (PL1 \(pl1 / 1000)W · EPP \(epp))"
            for btn in presetButtons {
                btn.font = NSFont.systemFont(ofSize: 10.5, weight: .regular)
                btn.contentTintColor = .secondaryLabelColor
            }
            footerStatusLabel.stringValue = "Custom sysctl · 2s refresh"
        }
    }

    private func refresh(forceDetails: Bool = false) {
        loadStaticRowsOnce()
        let now = Date()
        if now.timeIntervalSince(lastCpuCalc) >= 0.9, let ticks = readCpuTicks() {
            if let prev = prevTicks, ticks.total > prev.total {
                let busy = Double(ticks.total - ticks.idle - (prev.total - prev.idle))
                let pct = min(max(busy / Double(ticks.total - prev.total) * 100, 0), 100)
                lastCpuPct = pct
                lastCpuText = String(format: "%.0f%%", pct)
            }
            prevTicks = ticks
            lastCpuCalc = now
        }
        let showDetails = forceDetails || popover.isShown

        let sensorSample = readSensorData().map(decodeSensor)
        if let button = statusItem.button {
            let img = renderStatusBarImage(cpu: lastCpuText, gpuMhz: sensorSample?.gtActMhz)
            button.image = img
        }

        if !showDetails {
            if let s = sensorSample { prevSensor = s }
            return
        }

        // CPU card
        cpuValueLabel.stringValue = lastCpuText
        let cpuColor: NSColor = lastCpuPct > 85 ? .systemRed : (lastCpuPct > 60 ? .systemOrange : .systemBlue)
        cpuBar.setProgress(lastCpuPct / 100.0, color: cpuColor)

        // RAM card
        if let ram = readRam() {
            let pct = ram.usedBytes / ram.totalBytes
            ramValueLabel.stringValue = String(format: "%.1f / %.0f GiB", ram.usedBytes / 1073741824, ram.totalBytes / 1073741824)
            ramSubLabel.stringValue = String(format: "%.0f%% memory pressure", pct * 100)
            ramBar.setProgress(pct, color: pct > 0.85 ? .systemOrange : .systemTeal)
        } else {
            ramValueLabel.stringValue = "—"
            ramSubLabel.stringValue = "unavailable"
            ramBar.setProgress(0, color: .systemTeal)
        }

        // Sensors / GPU / Thermals
        if let s = sensorSample {
            var pkgW = 0.0, iaW = 0.0, gtW = 0.0
            var havePower = false
            if let p = prevSensor, s.energyShift > 0, s.tsNs > p.tsNs {
                let dt = Double(s.tsNs - p.tsNs) / 1e9
                let unit = 1.0 / Double(1 << s.energyShift)
                func watts(_ nowVal: UInt32, _ before: UInt32) -> Double { Double(nowVal &- before) * unit / dt }
                pkgW = watts(s.pkgEnergy, p.pkgEnergy)
                iaW = watts(s.iaEnergy, p.iaEnergy)
                gtW = watts(s.gtEnergy, p.gtEnergy)
                havePower = true
            }
            prevSensor = s

            cpuSubLabel.stringValue = havePower ? String(format: "Pkg %.1fW · IA %.1fW", pkgW, iaW) : "Pkg — · IA —"

            let cap = readSysctlInt32("debug.xepm.gpu_max_mhz") ?? 0
            let capSuffix = cap > 0 ? " (cap \(cap))" : ""
            if s.gtActMhz > 0 {
                gpuValueLabel.stringValue = "\(s.gtActMhz) MHz\(capSuffix)"
                gpuBar.setProgress(Double(s.gtActMhz) / 1250.0, color: .systemPurple)
            } else {
                gpuValueLabel.stringValue = "Idle (0 MHz)\(capSuffix)"
                gpuBar.setProgress(0, color: .systemPurple)
            }
            gpuSubLabel.stringValue = havePower
                ? String(format: "GPU %.1fW · req %u MHz", gtW, s.gtReqMhz)
                : "req \(s.gtReqMhz) MHz"

            tempValueLabel.stringValue = "\(s.pkgTempC) °C"
            let tFrac = s.tjMaxC > 0 ? Double(s.pkgTempC) / Double(s.tjMaxC) : 0
            let tColor: NSColor = s.pkgTempC >= 90 ? .systemRed : (s.pkgTempC >= 78 ? .systemOrange : .systemGreen)
            tempBar.setProgress(tFrac, color: tColor)
            tempSubLabel.stringValue = "Core \(s.coreTempC)° · TjMax \(s.tjMaxC)°"
        } else {
            cpuSubLabel.stringValue = "sensors unavailable"
            gpuValueLabel.stringValue = "—"
            gpuSubLabel.stringValue = "sensors unavailable"
            gpuBar.setProgress(0, color: .systemPurple)
            tempValueLabel.stringValue = "—"
            tempSubLabel.stringValue = "sensors unavailable"
            tempBar.setProgress(0, color: .systemGreen)
        }

        syncProfileRow()
    }
}

MainActor.assumeIsolated {
    let delegate = AppDelegate()
    NSApplication.shared.delegate = delegate
    NSApplication.shared.run()
}
