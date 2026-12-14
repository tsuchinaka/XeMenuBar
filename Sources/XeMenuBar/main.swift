// XeMenuBar: compact Liquid Glass menu-bar monitor & live profile switcher for XePlus.
// CPU/RAM from Mach, GPU watts/clock/thermals from debug.xepm.sensors, live profile
// switching via debug.xepm.profile (non-root CTLFLAG_ANYBODY with admin fallback),
// XePlus/XeGuC status from IORegistry & sysctl, Metal & Vulkan probes.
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

// MARK: - TGLPowerSample (RC6 ticks + timestamp from the Tiger Lake framebuffer)

struct GpuPowerSample {
    var valid = false
    var timestampNs: UInt64 = 0
    var rpstat1: UInt32 = 0
    var rc6Ticks: UInt32 = 0
    var reads: UInt64 = 0
}

/// Reads the read-only TGLPowerSample property XePlus publishes on
/// AppleIntelFramebufferController. The RC6 counter advances at 1280 ns/tick
/// (Linux i915 GEN6_RC6 semantics); the delta between two samples gives the
/// intel_gpu_top-style idle/busy split without any MMIO or forcewake in user space.
final class GpuPowerReader {
    private var service: io_service_t = IO_OBJECT_NULL

    deinit {
        if service != IO_OBJECT_NULL { IOObjectRelease(service) }
    }

    func read() -> GpuPowerSample? {
        if service == IO_OBJECT_NULL {
            var iter: io_iterator_t = IO_OBJECT_NULL
            guard IOServiceGetMatchingServices(kIOMainPortDefault,
                                               IOServiceMatching("AppleIntelFramebufferController"),
                                               &iter) == KERN_SUCCESS else { return nil }
            defer { IOObjectRelease(iter) }
            while true {
                let entry = IOIteratorNext(iter)
                if entry == IO_OBJECT_NULL { break }
                if let ref = IORegistryEntryCreateCFProperty(entry, "TGLPowerSample" as CFString,
                                                             kCFAllocatorDefault, 0) {
                    ref.release()
                    service = entry
                    break
                }
                IOObjectRelease(entry)
            }
        }
        guard service != IO_OBJECT_NULL,
              let unmanaged = IORegistryEntryCreateCFProperty(service, "TGLPowerSample" as CFString,
                                                              kCFAllocatorDefault, 0) else { return nil }
        let cf = unmanaged.takeRetainedValue()
        guard CFGetTypeID(cf) == CFDataGetTypeID(), let data = cf as? Data, data.count >= 128 else {
            return nil
        }
        let q: [UInt64] = data.withUnsafeBytes { raw in
            (0..<16).map { raw.loadUnaligned(fromByteOffset: $0 * 8, as: UInt64.self) }
        }
        var sample = GpuPowerSample()
        sample.valid = q[1] != 0
        sample.timestampNs = q[2]
        sample.rpstat1 = UInt32(truncatingIfNeeded: q[3])
        sample.rc6Ticks = UInt32(truncatingIfNeeded: q[4])
        sample.reads = q[11]
        return sample
    }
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

// MARK: - XePlus / XeGuC sysctl & IORegistry helpers

func cfStringValue(_ ref: CFTypeRef?) -> String? {
    guard let ref else { return nil }
    let tid = CFGetTypeID(ref)
    if tid == CFBooleanGetTypeID() { return (ref as! NSNumber).boolValue ? "Yes" : "No" }
    if tid == CFStringGetTypeID() { return (ref as! CFString) as String }
    if tid == CFNumberGetTypeID() { return (ref as! NSNumber).stringValue }
    if tid == CFDataGetTypeID() {
        let data = (ref as! CFData) as Data
        if let str = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: CharacterSet(charactersIn: "\0 \t\r\n")), !str.isEmpty {
            return str
        }
    }
    return nil
}

func igpuModelName() -> String? {
    var iter: io_iterator_t = IO_OBJECT_NULL
    guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOPCIDevice"), &iter) == KERN_SUCCESS else {
        return nil
    }
    defer { IOObjectRelease(iter) }
    while true {
        let entry = IOIteratorNext(iter)
        if entry == IO_OBJECT_NULL { break }
        defer { IOObjectRelease(entry) }
        if registryProperty(entry, "XePlusMetalFamily") != nil,
           let model = registryProperty(entry, "model") {
            return model
        }
        if let model = registryProperty(entry, "model"),
           model.localizedCaseInsensitiveContains("Intel") {
            return model
        }
    }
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

func readSysctlString(_ name: String) -> String? {
    var size = 0
    guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 1 else { return nil }
    var buf = [CChar](repeating: 0, count: size)
    guard sysctlbyname(name, &buf, &size, nil, 0) == 0 else { return nil }
    return String(cString: buf).trimmingCharacters(in: .whitespacesAndNewlines)
}

struct XeRuntimeInfo {
    var version = "not loaded"
    var flags: [String: String] = [:]
    var gucState: String?
    var gucNoCCS: String?
    var gucM3Patch: String?
    var slpcInfo: String?
}

func xePlusInfo() -> XeRuntimeInfo {
    var info = XeRuntimeInfo()
    let keys = ["TGLNoCCSReady", "TGLAutoHostSchedReady", "TGLResetDomainPollReady",
                "TGLGSYNCDisableReady", "TGLFenceKickReady",
                "TGLHostRPSReady", "TGLG4B0WorkaroundsReady", "TGLUnifiedMemReady"]
    let service = xePlusService()
    if service != IO_OBJECT_NULL {
        defer { IOObjectRelease(service) }
        if let v = registryProperty(service, "CFBundleVersion") { info.version = v }
    }
    let root = IORegistryGetRootEntry(kIOMainPortDefault)
    if root != IO_OBJECT_NULL {
        defer { IOObjectRelease(root) }
        for key in keys { info.flags[key] = registryProperty(root, key) ?? "?" }
        if let guc = registryProperty(root, "XeGuC") { info.gucState = guc }
        info.gucNoCCS = registryProperty(root, "G15NoCCS")
        info.gucM3Patch = registryProperty(root, "G15M3OficialPatch")
    }
    if info.gucState == nil {
        let res = IORegistryEntryFromPath(kIOMainPortDefault, "IOService:/IOResources")
        if res != IO_OBJECT_NULL {
            defer { IOObjectRelease(res) }
            info.gucState = registryProperty(res, "XeGuC")
        }
    }
    info.slpcInfo = readSysctlString("debug.g15g70slpc_info")
    return info
}

func parseFirstInt(after token: String, in text: String?) -> Int? {
    guard let text, let range = text.range(of: token) else { return nil }
    let tail = text[range.upperBound...].trimmingCharacters(in: .whitespaces)
    let digits = tail.prefix(while: { $0.isNumber })
    return Int(digits)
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
    let slpcMinMhz: Int32
    let slpcMaxMhz: Int32
}

let kPowerPresets: [PowerPreset] = [
    PowerPreset(stopIndex: 0, kernelId: 2, shortTitle: "Quiet", fullTitle: "Quiet",
                summary: "15W · 100–750 MHz · EPP 192", tint: .systemTeal,
                slpcMinMhz: 100, slpcMaxMhz: 750),
    PowerPreset(stopIndex: 1, kernelId: 0, shortTitle: "Balanced", fullTitle: "Balanced",
                summary: "28W · 350–1250 MHz · Balanced", tint: .systemBlue,
                slpcMinMhz: 350, slpcMaxMhz: 1250),
    PowerPreset(stopIndex: 2, kernelId: 3, shortTitle: "GPU", fullTitle: "GPU Focus",
                summary: "28W · 800–1250 MHz · iGPU Prio", tint: .systemPurple,
                slpcMinMhz: 800, slpcMaxMhz: 1250),
    PowerPreset(stopIndex: 3, kernelId: 1, shortTitle: "Perf", fullTitle: "Performance",
                summary: "28W · 650–1250 MHz · EPP 64", tint: .systemOrange,
                slpcMinMhz: 650, slpcMaxMhz: 1250),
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
        return "sys"
    }
}

// MARK: - Liquid Glass UI components (macOS 26 NSGlassEffectView + fallback)

final class GlassCardView: NSView {
    let bodyView = NSView()
    private var glassView: NSView?
    private var fallbackBg: NSVisualEffectView?
    private let radius: CGFloat

    var tintColor: NSColor? {
        didSet { applyTint() }
    }

    init(cornerRadius: CGFloat = 11, clear: Bool = false) {
        self.radius = cornerRadius
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        bodyView.translatesAutoresizingMaskIntoConstraints = false

        if #available(macOS 26.0, *) {
            let gv = NSGlassEffectView()
            gv.cornerRadius = cornerRadius
            gv.style = clear ? .clear : .regular
            gv.translatesAutoresizingMaskIntoConstraints = false
            gv.contentView = bodyView
            addSubview(gv)
            NSLayoutConstraint.activate([
                gv.leadingAnchor.constraint(equalTo: leadingAnchor),
                gv.trailingAnchor.constraint(equalTo: trailingAnchor),
                gv.topAnchor.constraint(equalTo: topAnchor),
                gv.bottomAnchor.constraint(equalTo: bottomAnchor),
            ])
            glassView = gv
        } else {
            wantsLayer = true
            layer?.cornerRadius = cornerRadius
            layer?.masksToBounds = true
            layer?.borderWidth = 0.5
            layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
            let vev = NSVisualEffectView()
            vev.material = .hudWindow
            vev.blendingMode = .withinWindow
            vev.state = .active
            vev.translatesAutoresizingMaskIntoConstraints = false
            addSubview(vev)
            addSubview(bodyView)
            NSLayoutConstraint.activate([
                vev.leadingAnchor.constraint(equalTo: leadingAnchor),
                vev.trailingAnchor.constraint(equalTo: trailingAnchor),
                vev.topAnchor.constraint(equalTo: topAnchor),
                vev.bottomAnchor.constraint(equalTo: bottomAnchor),
                bodyView.leadingAnchor.constraint(equalTo: leadingAnchor),
                bodyView.trailingAnchor.constraint(equalTo: trailingAnchor),
                bodyView.topAnchor.constraint(equalTo: topAnchor),
                bodyView.bottomAnchor.constraint(equalTo: bottomAnchor),
            ])
            fallbackBg = vev
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    private func applyTint() {
        if #available(macOS 26.0, *), let gv = glassView as? NSGlassEffectView {
            gv.tintColor = tintColor
        } else if let c = tintColor {
            layer?.backgroundColor = c.withAlphaComponent(0.14).cgColor
        } else {
            layer?.backgroundColor = nil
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
        layer?.cornerRadius = 5.5
        layer?.borderWidth = 0.5
        label.stringValue = text
        label.font = NSFont.systemFont(ofSize: 9.5, weight: .semibold)
        label.alignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            label.topAnchor.constraint(equalTo: topAnchor, constant: 1.5),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -1.5),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = tintColor.withAlphaComponent(0.18).cgColor
            layer?.borderColor = tintColor.withAlphaComponent(0.32).cgColor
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
        layer?.cornerRadius = 2
        layer?.masksToBounds = true
        fillLayer.cornerRadius = 2
        layer?.addSublayer(fillLayer)
        heightAnchor.constraint(equalToConstant: 4).isActive = true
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
            layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.12).cgColor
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

final class SparklineView: NSView {
    private var samples: [Double] = []
    private let maxSamples = 20
    private var strokeColor: NSColor = .systemBlue
    private var heightConstraint: NSLayoutConstraint?

    init(height: CGFloat = 14, fixedWidth: Bool = true) {
        super.init(frame: .zero)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        let hc = heightAnchor.constraint(equalToConstant: height)
        hc.isActive = true
        heightConstraint = hc
        if fixedWidth {
            widthAnchor.constraint(equalToConstant: 46).isActive = true
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    func setHeight(_ height: CGFloat) {
        heightConstraint?.constant = height
    }

    func push(_ value: Double, color: NSColor) {
        strokeColor = color
        samples.append(min(max(value, 0), 1))
        if samples.count > maxSamples { samples.removeFirst(samples.count - maxSamples) }
        // Hidden views (closed popover) keep their history without
        // scheduling redraws nobody will see.
        if window != nil { needsDisplay = true }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard samples.count >= 2 else { return }
        let w = bounds.width
        let h = bounds.height
        let step = w / CGFloat(maxSamples - 1)
        let startX = w - CGFloat(samples.count - 1) * step

        let line = NSBezierPath()
        let fill = NSBezierPath()
        for (i, v) in samples.enumerated() {
            let x = startX + CGFloat(i) * step
            let y = 1.5 + CGFloat(v) * (h - 3.0)
            let pt = NSPoint(x: x, y: y)
            if i == 0 {
                line.move(to: pt)
                fill.move(to: NSPoint(x: x, y: 0))
                fill.line(to: pt)
            } else {
                line.line(to: pt)
                fill.line(to: pt)
            }
        }
        fill.line(to: NSPoint(x: w, y: 0))
        fill.close()

        strokeColor.withAlphaComponent(0.18).setFill()
        fill.fill()
        strokeColor.withAlphaComponent(0.9).setStroke()
        line.lineWidth = 1.25
        line.lineJoinStyle = .round
        line.lineCapStyle = .round
        line.stroke()
    }
}

final class PresetPillButton: NSButton {
    var activeTint: NSColor = .systemBlue
    var isActive: Bool = false { didSet { needsDisplay = true; updateLayer() } }
    override var wantsUpdateLayer: Bool { true }

    init(title: String, tag: Int, tint: NSColor, target: AnyObject, action: Selector) {
        self.activeTint = tint
        super.init(frame: .zero)
        self.title = title
        self.tag = tag
        self.target = target
        self.action = action
        isBordered = false
        wantsLayer = true
        layer?.cornerRadius = 7
        layer?.borderWidth = 0.5
        font = NSFont.systemFont(ofSize: 10.5, weight: .medium)
        alignment = .center
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: 23).isActive = true
    }

    required init?(coder: NSCoder) { fatalError() }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            if isActive {
                layer?.backgroundColor = activeTint.withAlphaComponent(0.24).cgColor
                layer?.borderColor = activeTint.withAlphaComponent(0.50).cgColor
                contentTintColor = activeTint
                font = NSFont.systemFont(ofSize: 10.5, weight: .semibold)
            } else {
                layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.05).cgColor
                layer?.borderColor = NSColor.labelColor.withAlphaComponent(0.08).cgColor
                contentTintColor = .secondaryLabelColor
                font = NSFont.systemFont(ofSize: 10.5, weight: .medium)
            }
        }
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
        layer?.cornerRadius = 4.5
        dotLayer.cornerRadius = 2
        layer?.addSublayer(dotLayer)

        textLabel.stringValue = title
        textLabel.font = NSFont.monospacedSystemFont(ofSize: 9, weight: .medium)
        textLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(textLabel)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 17),
            textLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 11),
            textLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            textLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dotLayer.frame = CGRect(x: 4.5, y: (bounds.height - 4) / 2, width: 4, height: 4)
        CATransaction.commit()
    }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            if ready {
                layer?.backgroundColor = NSColor.systemGreen.withAlphaComponent(0.15).cgColor
                dotLayer.backgroundColor = NSColor.systemGreen.cgColor
                textLabel.textColor = .labelColor
            } else {
                layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.06).cgColor
                dotLayer.backgroundColor = NSColor.tertiaryLabelColor.cgColor
                textLabel.textColor = .secondaryLabelColor
            }
        }
    }

    func set(title: String, ready isReady: Bool) {
        textLabel.stringValue = title
        ready = isReady
        updateLayer()
    }
}

// The menu-bar status image is rendered by StatusIconRenderer (StatusIcon.swift).

// MARK: - App

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private enum PrefKeys {
        static let applyOnLaunch = "XeMenuBarApplyProfileOnLaunch"
        static let preferredProfileId = "XeMenuBarPreferredProfileId"
        static let detailsExpanded = "XeMenuBarDetailsExpanded"
    }

    private var statusItem: NSStatusItem!
    private var popover: NSPopover!
    private var timer: Timer?
    private var settings = AppSettings.load()
    private var settingsController: SettingsWindowController?
    private var eventMonitor: Any?
    private var moveMonitor: Any?
    private var kmutilLoading = false
    private var autoDismissItem: DispatchWorkItem?
    private var lastAutoDismissReset = Date.distantPast
    private var lastStatusKey = ""
    private var slpcRangeCache: (min: Int32, max: Int32, at: Date)?
    private var lastGucDetailUpdate = Date.distantPast

    // Header
    private var versionBadge: PillBadgeView!
    private var gucBadge: PillBadgeView!

    // Telemetry
    private var cpuValueLabel: NSTextField!
    private var cpuSubLabel: NSTextField!
    private var cpuBar: MetricBarView!
    private var cpuSpark: SparklineView!

    private var gpuValueLabel: NSTextField!
    private var gpuSubLabel: NSTextField!
    private var gpuBar: MetricBarView!
    private var gpuSpark: SparklineView!

    // GPU TOP (intel_gpu_top-style RC6 / busy / frequency / power card)
    private var gpuTopCard: GlassCardView!
    private var gpuTopBusyLabel: NSTextField!
    private var gpuTopRc6Label: NSTextField!
    private var gpuTopBar: MetricBarView!
    private var gpuTopSpark: SparklineView!
    private var gpuTopFullSpark: SparklineView!
    private var gpuTopFreqValue: NSTextField!
    private var gpuTopFreqSub: NSTextField!
    private var gpuTopPowerValue: NSTextField!
    private var gpuTopPowerSub: NSTextField!
    private var gpuTopRangeValue: NSTextField!
    private var gpuTopRangeSub: NSTextField!

    private var ramValueLabel: NSTextField!
    private var ramSubLabel: NSTextField!
    private var ramBar: MetricBarView!

    private var tempValueLabel: NSTextField!
    private var tempSubLabel: NSTextField!
    private var tempBar: MetricBarView!

    // Full-width sparklines (graph mode) and the card/grid refs settings toggle
    private var cpuFullSpark: SparklineView!
    private var gpuFullSpark: SparklineView!
    private var ramFullSpark: SparklineView!
    private var tempFullSpark: SparklineView!
    private var cpuCard: GlassCardView!
    private var gpuCard: GlassCardView!
    private var ramCard: GlassCardView!
    private var tempCard: GlassCardView!
    private var gridTopStack: NSStackView!
    private var gridMidStack: NSStackView!

    // Profile
    private var profileCard: GlassCardView!
    private var profileSpecLabel: NSTextField!
    private var presetButtons: [PresetPillButton] = []
    private var launchToggle: NSButton!
    private var profileStatusLabel: NSTextField!

    // Collapsible details
    private var detailsToggleBtn: NSButton!
    private var detailsSummaryLabel: NSTextField!
    private var detailsBodyStack: NSStackView!
    private var metalLabel: NSTextField!
    private var vulkanLabel: NSTextField!
    private var gucDetailLabel: NSTextField!
    private var flagChipList: [FlagChipView] = []

    // Footer
    private var footerStatusLabel: NSTextField!

    private var prevTicks: CpuTicks?
    private var prevSensor: SensorSample?
    private var lastCpuText = "—"
    private var lastCpuPct = 0.0
    private var lastCpuCalc = Date.distantPast
    private let vulkan = VulkanProbe()
    private let gpuPowerReader = GpuPowerReader()
    private var prevGpuPower: GpuPowerSample?
    private var gpuBusyPct: Double?
    private var gpuRc6Pct: Double?
    private let metalDevice = MTLCreateSystemDefaultDevice()
    private static var cachedXePlusVersion: String?
    private var cachedStaticLoaded = false
    private var applyingProfile = false
    private var detailsExpanded = false
    private var slpcActive = false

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
        // Accessory for the app's whole life: no dock icon, but windows can
        // become key normally. Flipping between .prohibited and .accessory
        // around the settings window/popover retriggered activation stalls.
        NSApp.setActivationPolicy(.accessory)
        // Accessory status-item apps have no visible windows most of the
        // time, which otherwise lets Automatic Termination kill us seconds
        // after LaunchServices starts the app. Opt out permanently.
        ProcessInfo.processInfo.disableAutomaticTermination("XeMenuBar lives in the menu bar with no visible windows")
        detailsExpanded = UserDefaults.standard.bool(forKey: PrefKeys.detailsExpanded)

        settings = AppSettings.load()

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.title = ""
            button.imagePosition = .imageOnly
            button.image = StatusIconRenderer.render(
                style: settings.statusStyle, primary: settings.statusPrimary,
                secondary: settings.statusSecondary, values: StatusValues())
            button.action = #selector(togglePopover)
            button.target = self
        }
        popover = NSPopover()
        popover.contentViewController = makeContent()
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self

        installEventMonitors()
        applySettingsToUI()
        applySavedProfileOnLaunchIfEnabled()
        refresh()
        restartTimer()
        // Build the settings window off the critical path so the first
        // click on Settings never pays its construction cost.
        DispatchQueue.main.async { [weak self] in _ = self?.settingsControllerIfNeeded() }
    }

    private func restartTimer() {
        timer?.invalidate()
        let interval = TimeInterval(max(settings.refreshSeconds, 1))
        let t = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        // Let the run loop coalesce wakeups instead of firing exactly on time.
        t.tolerance = interval * 0.25
        timer = t
    }

    /// Esc closes the popover. Key events are rare, so this monitor is
    /// cheap to keep for the app's life.
    private func installEventMonitors() {
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            if event.keyCode == 53, popover.isShown {
                popover.performClose(nil)
                return nil
            }
            return event
        }
    }

    /// Mouse-move feed for auto-dismiss, installed only while the popover
    /// is shown (and only when auto-dismiss is on) instead of taxing every
    /// mouse-move event the app ever sees.
    private func installMoveMonitorIfNeeded() {
        guard moveMonitor == nil, settings.autoDismissSeconds > 0 else { return }
        moveMonitor = NSEvent.addLocalMonitorForEvents(matching: .mouseMoved) { [weak self] event in
            guard let self, popover.isShown else { return event }
            let now = Date()
            if now.timeIntervalSince(lastAutoDismissReset) > 1.0 {
                lastAutoDismissReset = now
                scheduleAutoDismiss()
            }
            return event
        }
    }

    private func removeMoveMonitor() {
        if let moveMonitor {
            NSEvent.removeMonitor(moveMonitor)
            self.moveMonitor = nil
        }
    }

    private func scheduleAutoDismiss() {
        autoDismissItem?.cancel()
        autoDismissItem = nil
        guard settings.autoDismissSeconds > 0, popover.isShown else { return }
        let item = DispatchWorkItem { [weak self] in self?.popover.performClose(nil) }
        autoDismissItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + Double(settings.autoDismissSeconds), execute: item)
    }

    private func cancelAutoDismiss() {
        autoDismissItem?.cancel()
        autoDismissItem = nil
    }

    func popoverDidClose(_ notification: Notification) {
        cancelAutoDismiss()
        removeMoveMonitor()
    }

    private func applySavedProfileOnLaunchIfEnabled() {
        let defaults = UserDefaults.standard
        guard defaults.bool(forKey: PrefKeys.applyOnLaunch) else { return }
        let saved = Int32(defaults.integer(forKey: PrefKeys.preferredProfileId))
        guard presetForKernelId(saved) != nil else { return }
        if readSysctlInt32("debug.xepm.profile") != saved {
            _ = writeSysctlInt32("debug.xepm.profile", saved)
        }
        if let preset = presetForKernelId(saved) {
            _ = writeSysctlInt32("debug.g15g70slpc_max_mhz", preset.slpcMaxMhz)
            _ = writeSysctlInt32("debug.g15g70slpc_min_mhz", preset.slpcMinMhz)
        }
    }

    private func makeMetricCard(icon: String, tint: NSColor, title: String, withSparkline: Bool)
        -> (card: GlassCardView, value: NSTextField, sub: NSTextField, bar: MetricBarView, spark: SparklineView?, fullSpark: SparklineView) {
        let card = GlassCardView(cornerRadius: 11)
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 3
        stack.translatesAutoresizingMaskIntoConstraints = false

        let topRow = NSStackView()
        topRow.orientation = .horizontal
        topRow.spacing = 4
        topRow.alignment = .centerY
        let iconView = NSImageView()
        if let img = NSImage(systemSymbolName: icon, accessibilityDescription: nil) {
            iconView.image = img
            iconView.contentTintColor = tint
            iconView.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 10, weight: .semibold)
        }
        let titleLbl = NSTextField(labelWithString: title)
        titleLbl.font = NSFont.systemFont(ofSize: 10, weight: .semibold)
        titleLbl.textColor = .secondaryLabelColor
        topRow.addArrangedSubview(iconView)
        topRow.addArrangedSubview(titleLbl)
        topRow.addArrangedSubview(NSView())

        var spark: SparklineView? = nil
        if withSparkline {
            let sp = SparklineView(height: 14, fixedWidth: true)
            topRow.addArrangedSubview(sp)
            spark = sp
        }

        let valueLbl = NSTextField(labelWithString: "—")
        valueLbl.font = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .bold)
        valueLbl.lineBreakMode = .byTruncatingTail

        let bar = MetricBarView(frame: .zero)
        // Full-width sparkline: the visible graph in graph mode, hidden otherwise.
        let fullSpark = SparklineView(height: 16, fixedWidth: false)
        let subLbl = NSTextField(labelWithString: "—")
        subLbl.font = NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .regular)
        subLbl.textColor = .secondaryLabelColor
        subLbl.lineBreakMode = .byTruncatingTail

        stack.addArrangedSubview(topRow)
        stack.addArrangedSubview(valueLbl)
        stack.addArrangedSubview(bar)
        stack.addArrangedSubview(fullSpark)
        stack.addArrangedSubview(subLbl)

        card.bodyView.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: card.bodyView.leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: card.bodyView.trailingAnchor, constant: -8),
            stack.topAnchor.constraint(equalTo: card.bodyView.topAnchor, constant: 6),
            stack.bottomAnchor.constraint(equalTo: card.bodyView.bottomAnchor, constant: -6),
            topRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            bar.widthAnchor.constraint(equalTo: stack.widthAnchor),
            fullSpark.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])
        return (card, valueLbl, subLbl, bar, spark, fullSpark)
    }

    private func makeGpuTopColumn(title: String) -> (stack: NSStackView, value: NSTextField, sub: NSTextField) {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 1
        let titleLbl = NSTextField(labelWithString: title)
        titleLbl.font = NSFont.systemFont(ofSize: 8.5, weight: .semibold)
        titleLbl.textColor = .tertiaryLabelColor
        let value = NSTextField(labelWithString: "—")
        value.font = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .semibold)
        value.textColor = .labelColor
        value.lineBreakMode = .byTruncatingTail
        let sub = NSTextField(labelWithString: "—")
        sub.font = NSFont.monospacedDigitSystemFont(ofSize: 8.5, weight: .regular)
        sub.textColor = .secondaryLabelColor
        sub.lineBreakMode = .byTruncatingTail
        stack.addArrangedSubview(titleLbl)
        stack.addArrangedSubview(value)
        stack.addArrangedSubview(sub)
        return (stack, value, sub)
    }

    private func makeGpuTopCard() -> GlassCardView {
        let card = GlassCardView(cornerRadius: 11)
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false

        let topRow = NSStackView()
        topRow.orientation = .horizontal
        topRow.alignment = .centerY
        topRow.spacing = 4
        let iconView = NSImageView()
        if let img = NSImage(systemSymbolName: "speedometer", accessibilityDescription: nil) {
            iconView.image = img
            iconView.contentTintColor = .systemCyan
            iconView.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 10, weight: .semibold)
        }
        let titleLbl = NSTextField(labelWithString: "GPU TOP")
        titleLbl.font = NSFont.systemFont(ofSize: 10, weight: .semibold)
        titleLbl.textColor = .secondaryLabelColor
        gpuTopSpark = SparklineView(height: 14, fixedWidth: true)
        topRow.addArrangedSubview(iconView)
        topRow.addArrangedSubview(titleLbl)
        topRow.addArrangedSubview(NSView())
        topRow.addArrangedSubview(gpuTopSpark)

        let valueRow = NSStackView()
        valueRow.orientation = .horizontal
        valueRow.alignment = .firstBaseline
        valueRow.spacing = 4
        gpuTopBusyLabel = NSTextField(labelWithString: "—% busy")
        gpuTopBusyLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .bold)
        gpuTopBusyLabel.textColor = .labelColor
        gpuTopBusyLabel.lineBreakMode = .byTruncatingTail
        gpuTopRc6Label = NSTextField(labelWithString: "RC6 —")
        gpuTopRc6Label.font = NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .regular)
        gpuTopRc6Label.textColor = .secondaryLabelColor
        gpuTopRc6Label.alignment = .right
        valueRow.addArrangedSubview(gpuTopBusyLabel)
        valueRow.addArrangedSubview(NSView())
        valueRow.addArrangedSubview(gpuTopRc6Label)

        gpuTopBar = MetricBarView(frame: .zero)
        gpuTopFullSpark = SparklineView(height: 16, fixedWidth: false)

        let statsRow = NSStackView()
        statsRow.orientation = .horizontal
        statsRow.spacing = 6
        statsRow.distribution = .fillEqually
        let freq = makeGpuTopColumn(title: "FREQ")
        let power = makeGpuTopColumn(title: "POWER")
        let range = makeGpuTopColumn(title: "RANGE")
        gpuTopFreqValue = freq.value; gpuTopFreqSub = freq.sub
        gpuTopPowerValue = power.value; gpuTopPowerSub = power.sub
        gpuTopRangeValue = range.value; gpuTopRangeSub = range.sub
        statsRow.addArrangedSubview(freq.stack)
        statsRow.addArrangedSubview(power.stack)
        statsRow.addArrangedSubview(range.stack)

        stack.addArrangedSubview(topRow)
        stack.addArrangedSubview(valueRow)
        stack.addArrangedSubview(gpuTopBar)
        stack.addArrangedSubview(gpuTopFullSpark)
        stack.addArrangedSubview(statsRow)

        card.bodyView.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: card.bodyView.leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: card.bodyView.trailingAnchor, constant: -8),
            stack.topAnchor.constraint(equalTo: card.bodyView.topAnchor, constant: 6),
            stack.bottomAnchor.constraint(equalTo: card.bodyView.bottomAnchor, constant: -6),
            topRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            valueRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            gpuTopBar.widthAnchor.constraint(equalTo: stack.widthAnchor),
            gpuTopFullSpark.widthAnchor.constraint(equalTo: stack.widthAnchor),
            statsRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])
        return card
    }

    private func makeProfileCard() -> GlassCardView {
        let card = GlassCardView(cornerRadius: 11)
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 5
        stack.translatesAutoresizingMaskIntoConstraints = false

        // Segmented pill row
        let segRow = NSStackView()
        segRow.orientation = .horizontal
        segRow.distribution = .fillEqually
        segRow.spacing = 4
        presetButtons.removeAll()
        for preset in kPowerPresets {
            let btn = PresetPillButton(
                title: preset.shortTitle,
                tag: preset.stopIndex,
                tint: preset.tint,
                target: self,
                action: #selector(presetButtonClicked(_:))
            )
            presetButtons.append(btn)
            segRow.addArrangedSubview(btn)
        }

        // Compact info + launch toggle row
        let infoRow = NSStackView()
        infoRow.orientation = .horizontal
        infoRow.alignment = .centerY
        infoRow.spacing = 4

        profileSpecLabel = NSTextField(labelWithString: "28W · Stock HostRPS")
        profileSpecLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .regular)
        profileSpecLabel.textColor = .secondaryLabelColor
        profileSpecLabel.lineBreakMode = .byTruncatingTail

        profileStatusLabel = NSTextField(labelWithString: "")
        profileStatusLabel.font = NSFont.systemFont(ofSize: 9.5, weight: .medium)
        profileStatusLabel.textColor = .systemOrange
        profileStatusLabel.alignment = .right

        launchToggle = NSButton(checkboxWithTitle: "Auto", target: self, action: #selector(launchToggleChanged(_:)))
        launchToggle.controlSize = .mini
        launchToggle.font = NSFont.systemFont(ofSize: 9.5)
        launchToggle.toolTip = "Apply saved power profile on launch"
        launchToggle.state = UserDefaults.standard.bool(forKey: PrefKeys.applyOnLaunch) ? .on : .off

        infoRow.addArrangedSubview(profileSpecLabel)
        infoRow.addArrangedSubview(NSView())
        infoRow.addArrangedSubview(profileStatusLabel)
        infoRow.addArrangedSubview(launchToggle)

        stack.addArrangedSubview(segRow)
        stack.addArrangedSubview(infoRow)

        card.bodyView.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: card.bodyView.leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: card.bodyView.trailingAnchor, constant: -8),
            stack.topAnchor.constraint(equalTo: card.bodyView.topAnchor, constant: 7),
            stack.bottomAnchor.constraint(equalTo: card.bodyView.bottomAnchor, constant: -6),
            segRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            infoRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])
        return card
    }

    private func makeDetailsCard() -> GlassCardView {
        let card = GlassCardView(cornerRadius: 11)
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 5
        stack.translatesAutoresizingMaskIntoConstraints = false

        // Always-visible compact toggle header
        let headerRow = NSStackView()
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 5

        detailsToggleBtn = NSButton(title: "", target: self, action: #selector(toggleDetails))
        detailsToggleBtn.isBordered = false
        detailsToggleBtn.image = NSImage(
            systemSymbolName: detailsExpanded ? "chevron.down" : "chevron.right",
            accessibilityDescription: "Toggle Details"
        )?.withSymbolConfiguration(.init(pointSize: 9.5, weight: .semibold))
        detailsToggleBtn.contentTintColor = .secondaryLabelColor

        detailsSummaryLabel = NSTextField(labelWithString: "Stack & Flags")
        detailsSummaryLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .medium)
        detailsSummaryLabel.textColor = .secondaryLabelColor
        detailsSummaryLabel.lineBreakMode = .byTruncatingTail

        let clickGesture = NSClickGestureRecognizer(target: self, action: #selector(toggleDetails))
        headerRow.addGestureRecognizer(clickGesture)

        headerRow.addArrangedSubview(detailsToggleBtn)
        headerRow.addArrangedSubview(detailsSummaryLabel)
        headerRow.addArrangedSubview(NSView())

        // Expandable body
        detailsBodyStack = NSStackView()
        detailsBodyStack.orientation = .vertical
        detailsBodyStack.alignment = .leading
        detailsBodyStack.spacing = 4
        detailsBodyStack.isHidden = !detailsExpanded

        metalLabel = NSTextField(labelWithString: "Metal: —")
        metalLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .regular)
        metalLabel.lineBreakMode = .byTruncatingTail

        vulkanLabel = NSTextField(labelWithString: "Vulkan: —")
        vulkanLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .regular)
        vulkanLabel.lineBreakMode = .byTruncatingTail

        gucDetailLabel = NSTextField(labelWithString: "GuC: —")
        gucDetailLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .regular)
        gucDetailLabel.textColor = .secondaryLabelColor
        gucDetailLabel.lineBreakMode = .byTruncatingTail

        let grid = NSStackView()
        grid.orientation = .vertical
        grid.spacing = 3
        let row1 = NSStackView()
        row1.orientation = .horizontal
        row1.spacing = 4
        row1.distribution = .fillEqually
        let row2 = NSStackView()
        row2.orientation = .horizontal
        row2.spacing = 4
        row2.distribution = .fillEqually

        flagChipList.removeAll()
        for (idx, item) in Self.flagShortNames.enumerated() {
            let chip = FlagChipView(title: item.short)
            flagChipList.append(chip)
            if idx < 4 { row1.addArrangedSubview(chip) }
            else { row2.addArrangedSubview(chip) }
        }
        grid.addArrangedSubview(row1)
        grid.addArrangedSubview(row2)

        detailsBodyStack.addArrangedSubview(metalLabel)
        detailsBodyStack.addArrangedSubview(vulkanLabel)
        detailsBodyStack.addArrangedSubview(gucDetailLabel)
        detailsBodyStack.addArrangedSubview(grid)

        stack.addArrangedSubview(headerRow)
        stack.addArrangedSubview(detailsBodyStack)

        card.bodyView.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: card.bodyView.leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: card.bodyView.trailingAnchor, constant: -8),
            stack.topAnchor.constraint(equalTo: card.bodyView.topAnchor, constant: 6),
            stack.bottomAnchor.constraint(equalTo: card.bodyView.bottomAnchor, constant: -6),
            headerRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            detailsBodyStack.widthAnchor.constraint(equalTo: stack.widthAnchor),
            grid.widthAnchor.constraint(equalTo: detailsBodyStack.widthAnchor),
            row1.widthAnchor.constraint(equalTo: grid.widthAnchor),
            row2.widthAnchor.constraint(equalTo: grid.widthAnchor),
        ])
        return card
    }

    private func makeContent() -> NSViewController {
        let vc = NSViewController()
        let contentW: CGFloat = 284
        let rootW: CGFloat = 304

        let root = NSStackView()
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 6
        root.edgeInsets = NSEdgeInsets(top: 10, left: 10, bottom: 8, right: 10)
        root.translatesAutoresizingMaskIntoConstraints = false

        // Compact single-line header
        let header = NSStackView()
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = 6

        let iconView = NSImageView()
        if let img = NSImage(systemSymbolName: "gauge.with.dots.needle.67percent", accessibilityDescription: nil) {
            iconView.image = img
            iconView.contentTintColor = .systemBlue
            iconView.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
        }

        let title = NSTextField(labelWithString: "XePlus")
        title.font = NSFont.boldSystemFont(ofSize: 13)

        let gpuTag = NSTextField(labelWithString: "UHD G4")
        gpuTag.font = NSFont.systemFont(ofSize: 10.5, weight: .medium)
        gpuTag.textColor = .secondaryLabelColor

        gucBadge = PillBadgeView(text: "Host", tint: .secondaryLabelColor)
        versionBadge = PillBadgeView(text: "v—", tint: .systemGreen)

        header.addArrangedSubview(iconView)
        header.addArrangedSubview(title)
        header.addArrangedSubview(gpuTag)
        header.addArrangedSubview(NSView())
        header.addArrangedSubview(gucBadge)
        header.addArrangedSubview(versionBadge)

        // 2x2 Compact Telemetry Grid (with sparklines on CPU & iGPU)
        let cpuM = makeMetricCard(icon: "cpu", tint: .systemBlue, title: "CPU", withSparkline: true)
        cpuValueLabel = cpuM.value; cpuSubLabel = cpuM.sub; cpuBar = cpuM.bar; cpuSpark = cpuM.spark
        cpuFullSpark = cpuM.fullSpark; cpuCard = cpuM.card

        let gpuM = makeMetricCard(icon: "display", tint: .systemPurple, title: "iGPU", withSparkline: true)
        gpuValueLabel = gpuM.value; gpuSubLabel = gpuM.sub; gpuBar = gpuM.bar; gpuSpark = gpuM.spark
        gpuFullSpark = gpuM.fullSpark; gpuCard = gpuM.card

        gpuTopCard = makeGpuTopCard()

        let gridTop = NSStackView(views: [cpuM.card, gpuM.card])
        gridTop.orientation = .horizontal
        gridTop.spacing = 6
        gridTop.distribution = .fillEqually
        gridTopStack = gridTop

        let ramM = makeMetricCard(icon: "memorychip", tint: .systemTeal, title: "RAM", withSparkline: false)
        ramValueLabel = ramM.value; ramSubLabel = ramM.sub; ramBar = ramM.bar
        ramFullSpark = ramM.fullSpark; ramCard = ramM.card

        let tempM = makeMetricCard(icon: "thermometer.medium", tint: .systemOrange, title: "Temp", withSparkline: false)
        tempValueLabel = tempM.value; tempSubLabel = tempM.sub; tempBar = tempM.bar
        tempFullSpark = tempM.fullSpark; tempCard = tempM.card

        let gridMid = NSStackView(views: [ramM.card, tempM.card])
        gridMid.orientation = .horizontal
        gridMid.spacing = 6
        gridMid.distribution = .fillEqually
        gridMidStack = gridMid

        profileCard = makeProfileCard()
        let detailsCard = makeDetailsCard()

        // Compact footer
        let footer = NSStackView()
        footer.orientation = .horizontal
        footer.alignment = .centerY
        footer.spacing = 6

        footerStatusLabel = NSTextField(labelWithString: "2s")
        footerStatusLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .regular)
        footerStatusLabel.textColor = .tertiaryLabelColor

        let settingsBtn = NSButton(title: "", target: self, action: #selector(openSettings))
        settingsBtn.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: "Settings")?
            .withSymbolConfiguration(.init(pointSize: 10.5, weight: .medium))
        settingsBtn.bezelStyle = .rounded
        settingsBtn.controlSize = .mini
        settingsBtn.toolTip = "XeMenuBar settings"

        let refreshBtn = NSButton(title: "", target: self, action: #selector(manualRefresh))
        refreshBtn.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: "Refresh")?
            .withSymbolConfiguration(.init(pointSize: 10.5, weight: .medium))
        refreshBtn.bezelStyle = .rounded
        refreshBtn.controlSize = .mini

        let quitBtn = NSButton(title: "Quit", target: self, action: #selector(quitApp))
        quitBtn.bezelStyle = .rounded
        quitBtn.controlSize = .mini
        quitBtn.font = NSFont.systemFont(ofSize: 10)

        footer.addArrangedSubview(footerStatusLabel)
        footer.addArrangedSubview(NSView())
        footer.addArrangedSubview(settingsBtn)
        footer.addArrangedSubview(refreshBtn)
        footer.addArrangedSubview(quitBtn)

        root.addArrangedSubview(header)
        root.addArrangedSubview(gridTop)
        root.addArrangedSubview(gpuTopCard)
        root.addArrangedSubview(gridMid)
        root.addArrangedSubview(profileCard)
        root.addArrangedSubview(detailsCard)
        root.addArrangedSubview(footer)

        NSLayoutConstraint.activate([
            root.widthAnchor.constraint(equalToConstant: rootW),
            header.widthAnchor.constraint(equalToConstant: contentW),
            gridTop.widthAnchor.constraint(equalToConstant: contentW),
            gpuTopCard.widthAnchor.constraint(equalToConstant: contentW),
            gridMid.widthAnchor.constraint(equalToConstant: contentW),
            profileCard.widthAnchor.constraint(equalToConstant: contentW),
            detailsCard.widthAnchor.constraint(equalToConstant: contentW),
            footer.widthAnchor.constraint(equalToConstant: contentW),
        ])

        // Native translucent backdrop + Tahoe NSGlassEffectContainerView batching
        let backdrop = NSVisualEffectView()
        backdrop.material = .popover
        backdrop.blendingMode = .behindWindow
        backdrop.state = .active

        if #available(macOS 26.0, *) {
            let container = NSGlassEffectContainerView()
            container.spacing = 0
            container.translatesAutoresizingMaskIntoConstraints = false
            container.contentView = root
            backdrop.addSubview(container)
            NSLayoutConstraint.activate([
                container.leadingAnchor.constraint(equalTo: backdrop.leadingAnchor),
                container.trailingAnchor.constraint(equalTo: backdrop.trailingAnchor),
                container.topAnchor.constraint(equalTo: backdrop.topAnchor),
                container.bottomAnchor.constraint(equalTo: backdrop.bottomAnchor),
            ])
        } else {
            backdrop.addSubview(root)
            NSLayoutConstraint.activate([
                root.leadingAnchor.constraint(equalTo: backdrop.leadingAnchor),
                root.trailingAnchor.constraint(equalTo: backdrop.trailingAnchor),
                root.topAnchor.constraint(equalTo: backdrop.topAnchor),
                root.bottomAnchor.constraint(equalTo: backdrop.bottomAnchor),
            ])
        }

        vc.view = backdrop
        return vc
    }

    // MARK: - Actions

    @objc private func togglePopover() {
        // Right-click (or Ctrl-click) on the status item opens settings.
        if let event = NSApp.currentEvent,
           event.type == .rightMouseDown || event.modifierFlags.contains(.control) {
            openSettings()
            return
        }
        guard let button = statusItem.button else { return }
        if popover.isShown { popover.performClose(nil) }
        else {
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            refresh(forceDetails: true)
            lastAutoDismissReset = Date()
            installMoveMonitorIfNeeded()
            scheduleAutoDismiss()
        }
    }

    private func settingsControllerIfNeeded() -> SettingsWindowController {
        if let settingsController { return settingsController }
        let controller = SettingsWindowController()
        controller.onSettingsChanged = { [weak self] newSettings in
            guard let self else { return }
            settings = newSettings
            settings.save()
            applySettingsToUI()
            restartTimer()
            lastStatusKey = ""
            refresh(forceDetails: true)
            installMoveMonitorIfNeeded()
            if popover.isShown { scheduleAutoDismiss() }
        }
        controller.onLaunchProfileChanged = { [weak self] applyOnLaunch, preferredKernelId in
            guard let self else { return }
            let defaults = UserDefaults.standard
            defaults.set(applyOnLaunch, forKey: PrefKeys.applyOnLaunch)
            if let preferredKernelId {
                defaults.set(Int(preferredKernelId), forKey: PrefKeys.preferredProfileId)
            }
            launchToggle?.state = applyOnLaunch ? .on : .off
            if slpcActive { updateGucDetailLine(force: true) }
        }
        controller.onLoginItemChanged = { [weak self] enabled in
            SettingsWindowController.setLoginItem(enabled)
            self?.settingsController?.syncLoginItem(SettingsWindowController.loginItemEnabled())
        }
        settingsController = controller
        return controller
    }

    @objc private func openSettings() {
        if popover.isShown { popover.performClose(nil) }
        let controller = settingsControllerIfNeeded()
        // Present on the next run-loop turn, after any popover close
        // animation has started, instead of fighting it synchronously.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let defaults = UserDefaults.standard
            let preferred = defaults.object(forKey: PrefKeys.preferredProfileId) != nil
                ? Int32(defaults.integer(forKey: PrefKeys.preferredProfileId)) : nil
            controller.present(
                settings: settings,
                applyOnLaunch: defaults.bool(forKey: PrefKeys.applyOnLaunch),
                preferredKernelId: preferred,
                loginEnabled: SettingsWindowController.loginItemEnabled()
            )
        }
    }

    private func applySettingsToUI() {
        applyCardVisibility()
        applyMetricMode()
        if let launchToggle {
            launchToggle.state = UserDefaults.standard.bool(forKey: PrefKeys.applyOnLaunch) ? .on : .off
        }
    }

    private func applyCardVisibility() {
        func setCard(_ card: GlassCardView, in stack: NSStackView, visible: Bool) {
            let present = stack.arrangedSubviews.contains(card)
            if visible, !present { stack.addArrangedSubview(card) }
            if !visible, present { stack.removeArrangedSubview(card) }
        }
        setCard(cpuCard, in: gridTopStack, visible: settings.showCpuCard)
        setCard(gpuCard, in: gridTopStack, visible: settings.showGpuCard)
        setCard(ramCard, in: gridMidStack, visible: settings.showRamCard)
        setCard(tempCard, in: gridMidStack, visible: settings.showTempCard)
        gpuTopCard.isHidden = !settings.showGpuTopCard
    }

    private func applyMetricMode() {
        let mode = settings.metricDisplayMode
        func apply(bar: MetricBarView, headerSpark: SparklineView?, fullSpark: SparklineView) {
            bar.isHidden = mode != .percent
            headerSpark?.isHidden = mode != .percent
            fullSpark.isHidden = mode == .minimal
            fullSpark.setHeight(mode == .graph ? 24 : 16)
        }
        apply(bar: cpuBar, headerSpark: cpuSpark, fullSpark: cpuFullSpark)
        apply(bar: gpuBar, headerSpark: gpuSpark, fullSpark: gpuFullSpark)
        apply(bar: ramBar, headerSpark: nil, fullSpark: ramFullSpark)
        apply(bar: tempBar, headerSpark: nil, fullSpark: tempFullSpark)
        apply(bar: gpuTopBar, headerSpark: gpuTopSpark, fullSpark: gpuTopFullSpark)
    }

    private func cachedSlpcRange() -> (min: Int32, max: Int32) {
        if let cache = slpcRangeCache,
           Date().timeIntervalSince(cache.at) < 10 {
            return (cache.min, cache.max)
        }
        let lo = readSysctlInt32("debug.g15g70slpc_min_mhz") ?? 350
        let hi = readSysctlInt32("debug.g15g70slpc_max_mhz") ?? 1250
        slpcRangeCache = (lo, hi, Date())
        return (lo, hi)
    }

    @objc private func toggleDetails() {
        detailsExpanded.toggle()
        UserDefaults.standard.set(detailsExpanded, forKey: PrefKeys.detailsExpanded)
        detailsBodyStack.isHidden = !detailsExpanded
        detailsToggleBtn.image = NSImage(
            systemSymbolName: detailsExpanded ? "chevron.down" : "chevron.right",
            accessibilityDescription: "Toggle Details"
        )?.withSymbolConfiguration(.init(pointSize: 9.5, weight: .semibold))
    }

    @objc private func manualRefresh() {
        cachedStaticLoaded = false
        refresh(forceDetails: true)
    }

    @objc private func quitApp() { NSApp.terminate(nil) }

    @objc private func launchToggleChanged(_ sender: NSButton) {
        let enabled = sender.state == .on
        UserDefaults.standard.set(enabled, forKey: PrefKeys.applyOnLaunch)
        if enabled, let prof = readSysctlInt32("debug.xepm.profile"), presetForKernelId(prof) != nil {
            UserDefaults.standard.set(Int(prof), forKey: PrefKeys.preferredProfileId)
        }
        if slpcActive { updateGucDetailLine() }
        syncProfileRow()
    }

    @objc private func presetButtonClicked(_ sender: NSButton) {
        let idx = min(max(sender.tag, 0), kPowerPresets.count - 1)
        selectPreset(kPowerPresets[idx])
    }

    private func selectPreset(_ preset: PowerPreset) {
        guard !applyingProfile else { return }
        applyingProfile = true
        profileStatusLabel.stringValue = "…"

        let err = writeSysctlInt32("debug.xepm.profile", preset.kernelId)
        if err == 0 {
            _ = writeSysctlInt32("debug.g15g70slpc_max_mhz", preset.slpcMaxMhz)
            _ = writeSysctlInt32("debug.g15g70slpc_min_mhz", preset.slpcMinMhz)
            UserDefaults.standard.set(Int(preset.kernelId), forKey: PrefKeys.preferredProfileId)
            profileStatusLabel.stringValue = ""
            applyingProfile = false
            refresh(forceDetails: true)
            return
        }

        if err == EPERM {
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
                        self.profileStatusLabel.stringValue = ""
                    } else {
                        self.profileStatusLabel.stringValue = "Denied"
                    }
                    self.refresh(forceDetails: true)
                }
            }
            return
        }

        applyingProfile = false
        profileStatusLabel.stringValue = "err \(err)"
        if slpcActive { updateGucDetailLine() }
        syncProfileRow()
    }

    // MARK: - Refresh

    /// `kmutil showloaded` can take seconds cold; never run it on the main
    /// thread. The registry version shows immediately and the badge is
    /// corrected when the probe lands.
    private func loadKmutilVersionAsync() {
        guard !kmutilLoading, Self.cachedXePlusVersion == nil else { return }
        kmutilLoading = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let version = loadedXePlusVersionViaKmutil()
            Task { @MainActor [weak self] in
                guard let self else { return }
                kmutilLoading = false
                if let version {
                    Self.cachedXePlusVersion = version
                    if version == "not loaded" {
                        versionBadge.set(text: "Off", tint: .systemOrange)
                    } else {
                        versionBadge.set(text: "v\(version)", tint: .systemGreen)
                    }
                }
            }
        }
    }

    private func loadStaticRowsOnce() {
        guard !cachedStaticLoaded else { return }
        cachedStaticLoaded = true
        let info = xePlusInfo()
        if Self.cachedXePlusVersion == nil { loadKmutilVersionAsync() }
        let ver = Self.cachedXePlusVersion ?? info.version
        if ver == "not loaded" {
            versionBadge.set(text: "Off", tint: .systemOrange)
        } else {
            versionBadge.set(text: "v\(ver)", tint: .systemGreen)
        }

        // GuC / SLPC badge
        slpcActive = (info.slpcInfo?.contains("RUNNING") == true)
        if slpcActive {
            gucBadge.set(text: "GuC·SLPC", tint: .systemCyan)
        } else if let guc = info.gucState {
            if guc.contains("Swapped70") {
                gucBadge.set(text: "GuC 70", tint: .systemCyan)
            } else if guc.contains("Armed") {
                gucBadge.set(text: "GuC Armed", tint: .systemIndigo)
            } else {
                gucBadge.set(text: "GuC", tint: .systemBlue)
            }
        } else {
            gucBadge.set(text: "HostRPS", tint: .secondaryLabelColor)
        }

        let gucMode = (info.gucState != nil) || slpcActive
        let chipStates: [(title: String, ok: Bool)]
        if gucMode {
            let gucSwapped = info.gucState?.contains("Swapped70") == true
            let m3Ready = info.gucM3Patch == "Ready"
            let noCcsOk = (info.gucNoCCS == "Yes") || (info.flags["TGLNoCCSReady"] == "Yes")
            chipStates = [
                ("GuC70", gucSwapped),
                ("SLPC", slpcActive),
                ("M3", m3Ready),
                ("NoCCS", noCcsOk),
                ("GSYNC", info.flags["TGLGSYNCDisableReady"] == "Yes"),
                ("Fence", info.flags["TGLFenceKickReady"] == "Yes"),
                ("B0", info.flags["TGLG4B0WorkaroundsReady"] == "Yes"),
                ("Unified", info.flags["TGLUnifiedMemReady"] == "Yes"),
            ]
        } else {
            chipStates = Self.flagShortNames.map { ($0.short, info.flags[$0.key] == "Yes") }
        }

        var readyCount = 0
        for (idx, item) in chipStates.enumerated() where idx < flagChipList.count {
            if item.ok { readyCount += 1 }
            flagChipList[idx].set(title: item.title, ready: item.ok)
        }

        let metalOk = metalDevice != nil
        if let device = metalDevice {
            let resolvedName: String
            if device.name.localizedCaseInsensitiveContains("Unknown"),
               let model = igpuModelName() {
                resolvedName = model
            } else {
                resolvedName = device.name
            }
            metalLabel.stringValue = "Metal: \(resolvedName) · \(device.recommendedMaxWorkingSetSize / 1048576) MB"
        } else {
            metalLabel.stringValue = "Metal: no device"
        }

        let vkApi = vulkan.available ? vulkan.apiVersion() : nil
        if let api = vkApi {
            vulkanLabel.stringValue = "Vulkan: \(api) · MoltenVK (\(vulkan.source))"
        } else {
            vulkanLabel.stringValue = vulkan.available ? "Vulkan: error" : "Vulkan: none"
        }

        updateGucDetailLine(info.gucState, force: true)

        let mTag = metalOk ? "Metal" : "No Metal"
        let vTag = vkApi != nil ? "VK \(vkApi!)" : "No VK"
        detailsSummaryLabel.stringValue = "\(mTag) · \(vTag) · \(readyCount)/\(chipStates.count) flags"
    }

    private func updateGucDetailLine(_ gucState: String? = nil, force: Bool = false) {
        // Two extra sysctl string reads per tick is wasteful; the GuC line
        // only needs a 15 s cadence unless something forced a refresh.
        if !force, Date().timeIntervalSince(lastGucDetailUpdate) < 15 { return }
        lastGucDetailUpdate = Date()
        if let slpc = readSysctlString("debug.g15g70slpc_info") {
            let resets = parseFirstInt(after: "resets ", in: slpc) ?? 0
            let hangs = max(resets - 1, 0)
            let sba = readSysctlString("debug.g15g70sba_info")
            let batches = parseFirstInt(after: "batches ", in: sba) ?? 0
            let bStr = batches >= 1000 ? String(format: "%.1fk", Double(batches) / 1000.0) : "\(batches)"
            let state = slpc.contains("RUNNING") ? "RUNNING" : "IDLE"
            gucDetailLabel.stringValue = "GuC 70 · SLPC \(state) · \(hangs) hangs · \(bStr) batches"
            gucDetailLabel.textColor = hangs > 0 ? .systemOrange : .secondaryLabelColor
        } else if let guc = gucState {
            gucDetailLabel.stringValue = "XeGuC: \(guc)"
            gucDetailLabel.textColor = .secondaryLabelColor
        } else {
            gucDetailLabel.stringValue = "Scheduler: HostRPS"
            gucDetailLabel.textColor = .secondaryLabelColor
        }
    }

    private func syncProfileRow() {
        guard !applyingProfile else { return }
        guard let prof = readSysctlInt32("debug.xepm.profile") else {
            profileSpecLabel.stringValue = "xepm profile unavailable"
            for btn in presetButtons { btn.isEnabled = false; btn.isActive = false }
            return
        }

        if let preset = presetForKernelId(prof) {
            profileSpecLabel.stringValue = preset.summary
            profileCard.tintColor = preset.tint.withAlphaComponent(0.10)
            for btn in presetButtons {
                btn.isEnabled = true
                btn.isActive = (btn.tag == preset.stopIndex)
            }
            if UserDefaults.standard.bool(forKey: PrefKeys.applyOnLaunch) {
                footerStatusLabel.stringValue = "Auto: \(preset.shortTitle) · \(settings.refreshSeconds)s"
            } else {
                footerStatusLabel.stringValue = "\(settings.refreshSeconds)s refresh"
            }
        } else {
            let pl1 = readSysctlInt32("debug.xepm.pl1_mw") ?? 0
            let epp = readSysctlInt32("debug.xepm.epp") ?? -1
            profileSpecLabel.stringValue = "Custom · PL1 \(pl1 / 1000)W · EPP \(epp)"
            profileCard.tintColor = nil
            for btn in presetButtons { btn.isEnabled = true; btn.isActive = false }
            footerStatusLabel.stringValue = "Custom · \(settings.refreshSeconds)s"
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
        let liveGtMhz: UInt32 = {
            if let m = sensorSample?.gtActMhz, m > 0 { return m }
            if slpcActive, let gm = readSysctlInt32("debug.g15g70gt_act_mhz"), gm > 0 {
                return UInt32(gm)
            }
            return 0
        }()
        var pkgW = 0.0, iaW = 0.0, gtW = 0.0
        var havePower = false
        if let s = sensorSample {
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
        }

        // RC6/busy split comes from TGLPowerSample when the popover (GPU TOP
        // card) or a menu-bar busy/RC6 metric needs it.
        let statusUsesBusy = settings.statusPrimary == .gpuBusy || settings.statusPrimary == .rc6
            || settings.statusSecondary == .gpuBusy || settings.statusSecondary == .rc6
        if showDetails || statusUsesBusy {
            if let sample = gpuPowerReader.read() {
                if sample.valid, let prev = prevGpuPower, prev.valid,
                   sample.timestampNs > prev.timestampNs {
                    let dt = Double(sample.timestampNs - prev.timestampNs)
                    let dticks = UInt32(sample.rc6Ticks &- prev.rc6Ticks)
                    let idle = min(max(Double(dticks) * 1280.0 / dt * 100.0, 0.0), 100.0)
                    gpuRc6Pct = idle
                    gpuBusyPct = 100.0 - idle
                }
                if sample.valid {
                    prevGpuPower = sample
                } else {
                    prevGpuPower = nil
                    gpuRc6Pct = nil
                    gpuBusyPct = nil
                }
            } else {
                prevGpuPower = nil
                gpuRc6Pct = nil
                gpuBusyPct = nil
            }
        }

        // RAM is only sampled when the popover shows it or the status
        // item's configured metric needs it.
        let statusUsesRam = settings.statusPrimary == .ram || settings.statusSecondary == .ram
        let ramNow = (showDetails || statusUsesRam) ? readRam() : nil

        if let button = statusItem.button {
            let gpuBarText: String
            if liveGtMhz > 0 {
                gpuBarText = "\(liveGtMhz)M"
            } else if slpcActive {
                gpuBarText = havePower ? String(format: "%.1fW", gtW) : "SLPC"
            } else if sensorSample != nil {
                gpuBarText = "0M"
            } else {
                gpuBarText = "—M"
            }
            var values = StatusValues()
            values.cpuText = lastCpuText
            values.gpuText = gpuBarText
            values.gpuBusyText = gpuBusyPct.map { String(format: "%.0f%%", $0) } ?? "—%"
            values.rc6Text = gpuRc6Pct.map { String(format: "%.0f%%", $0) } ?? "—%"
            values.wattsText = havePower ? String(format: "%.1fW", gtW) : "—W"
            if let s = sensorSample {
                values.tempText = "\(s.pkgTempC)°"
            }
            if let ram = ramNow {
                values.ramText = String(format: "%.1fG", ram.usedBytes / 1073741824)
            }
            let primaryText = values.text(for: settings.statusPrimary)
            let secondaryText = settings.statusSecondary.map { values.text(for: $0) } ?? ""
            let key = "\(settings.statusStyle.rawValue)|\(settings.statusPrimary.rawValue)|\(primaryText)"
                + "|\(settings.statusSecondary?.rawValue ?? "none")|\(secondaryText)"
            if key != lastStatusKey {
                lastStatusKey = key
                button.image = StatusIconRenderer.render(
                    style: settings.statusStyle, primary: settings.statusPrimary,
                    secondary: settings.statusSecondary, values: values)
            }
        }

        // Always record sparkline history even when popover is closed;
        // SparklineView.push skips the redraw while its window is gone.
        let cpuColor: NSColor = lastCpuPct > 85 ? .systemRed : (lastCpuPct > 60 ? .systemOrange : .systemBlue)
        cpuSpark.push(lastCpuPct / 100.0, color: cpuColor)
        cpuFullSpark.push(lastCpuPct / 100.0, color: cpuColor)
        if sensorSample != nil {
            let gpuFrac: Double
            let gpuColor: NSColor
            if liveGtMhz > 0 {
                gpuFrac = Double(liveGtMhz) / 1250.0
                gpuColor = slpcActive ? .systemCyan : .systemPurple
            } else if slpcActive, havePower {
                gpuFrac = min(gtW / 12.0, 1.0)
                gpuColor = .systemCyan
            } else {
                gpuFrac = 0
                gpuColor = .systemPurple
            }
            gpuSpark.push(gpuFrac, color: gpuColor)
            gpuFullSpark.push(gpuFrac, color: gpuColor)
            if let busy = gpuBusyPct {
                let bFrac = busy / 100.0
                let bColor: NSColor = busy > 85 ? .systemRed : (busy > 60 ? .systemOrange : .systemCyan)
                gpuTopSpark.push(bFrac, color: bColor)
                gpuTopFullSpark.push(bFrac, color: bColor)
            }
            if let s = sensorSample {
                let tFrac = s.tjMaxC > 0 ? Double(s.pkgTempC) / Double(s.tjMaxC) : 0
                let tColor: NSColor = s.pkgTempC >= 90 ? .systemRed : (s.pkgTempC >= 78 ? .systemOrange : .systemGreen)
                tempFullSpark.push(tFrac, color: tColor)
            }
        }

        if !showDetails {
            return
        }

        // CPU card
        cpuValueLabel.stringValue = lastCpuText
        cpuBar.setProgress(lastCpuPct / 100.0, color: cpuColor)

        // RAM card
        if let ram = ramNow {
            let pct = ram.usedBytes / ram.totalBytes
            ramValueLabel.stringValue = String(format: "%.1f / %.0fG", ram.usedBytes / 1073741824, ram.totalBytes / 1073741824)
            ramSubLabel.stringValue = String(format: "%.0f%% used", pct * 100)
            let ramColor: NSColor = pct > 0.85 ? .systemOrange : .systemTeal
            ramBar.setProgress(pct, color: ramColor)
            ramFullSpark.push(pct, color: ramColor)
        } else {
            ramValueLabel.stringValue = "—"
            ramSubLabel.stringValue = "unavailable"
            ramBar.setProgress(0, color: .systemTeal)
        }

        // Sensors / GPU / Thermals
        if let s = sensorSample {
            cpuSubLabel.stringValue = havePower ? String(format: "Pkg %.1fW · IA %.1fW", pkgW, iaW) : "Pkg — · IA —"

            let cap = readSysctlInt32("debug.xepm.gpu_max_mhz") ?? 0
            let capSuffix = cap > 0 ? " /\(cap)" : ""
            if liveGtMhz > 0 {
                gpuValueLabel.stringValue = "\(liveGtMhz) MHz\(capSuffix)"
                gpuBar.setProgress(Double(liveGtMhz) / 1250.0, color: slpcActive ? .systemCyan : .systemPurple)
                if slpcActive {
                    let range = cachedSlpcRange()
                    gpuSubLabel.stringValue = havePower
                        ? String(format: "%.1fW · SLPC %d–%d", gtW, range.min, range.max)
                        : "SLPC \(range.min)–\(range.max) MHz"
                } else {
                    gpuSubLabel.stringValue = havePower
                        ? String(format: "%.1fW · req %u", gtW, s.gtReqMhz)
                        : "req \(s.gtReqMhz) MHz"
                }
            } else if slpcActive {
                let range = cachedSlpcRange()
                gpuValueLabel.stringValue = havePower ? String(format: "SLPC %.1fW", gtW) : "SLPC Auto"
                gpuBar.setProgress(havePower ? min(gtW / 12.0, 1.0) : 0.15, color: .systemCyan)
                gpuSubLabel.stringValue = "GuC 70 · \(range.min)–\(range.max) MHz"
            } else {
                gpuValueLabel.stringValue = "Idle\(capSuffix)"
                gpuBar.setProgress(0, color: .systemPurple)
                gpuSubLabel.stringValue = havePower
                    ? String(format: "%.1fW · req %u", gtW, s.gtReqMhz)
                    : "req \(s.gtReqMhz) MHz"
            }

            tempValueLabel.stringValue = "\(s.pkgTempC)°C"
            let tFrac = s.tjMaxC > 0 ? Double(s.pkgTempC) / Double(s.tjMaxC) : 0
            let tColor: NSColor = s.pkgTempC >= 90 ? .systemRed : (s.pkgTempC >= 78 ? .systemOrange : .systemGreen)
            tempBar.setProgress(tFrac, color: tColor)
            tempSubLabel.stringValue = "Core \(s.coreTempC)° · Tj \(s.tjMaxC)°"
        } else {
            cpuSubLabel.stringValue = "no sensors"
            gpuValueLabel.stringValue = "—"
            gpuSubLabel.stringValue = "no sensors"
            gpuBar.setProgress(0, color: .systemPurple)
            tempValueLabel.stringValue = "—"
            tempSubLabel.stringValue = "no sensors"
            tempBar.setProgress(0, color: .systemGreen)
        }

        // GPU TOP card (intel_gpu_top-style busy / RC6 / frequency / power)
        if let busy = gpuBusyPct, let rc6 = gpuRc6Pct {
            gpuTopBusyLabel.stringValue = String(format: "%.0f%% busy", busy)
            gpuTopRc6Label.stringValue = String(format: "RC6 %.0f%%", rc6)
            let bColor: NSColor = busy > 85 ? .systemRed : (busy > 60 ? .systemOrange : .systemCyan)
            gpuTopBar.setProgress(busy / 100.0, color: bColor)
        } else {
            gpuTopBusyLabel.stringValue = "—% busy"
            gpuTopRc6Label.stringValue = "RC6 —"
            gpuTopBar.setProgress(0, color: .systemCyan)
        }
        let range = cachedSlpcRange()
        gpuTopFreqValue.stringValue = liveGtMhz > 0 ? "\(liveGtMhz) MHz" : "— MHz"
        let reqMhz = Int(sensorSample?.gtReqMhz ?? 0)
        if reqMhz > 0 {
            gpuTopFreqSub.stringValue = "req \(reqMhz) MHz"
        } else if slpcActive {
            gpuTopFreqSub.stringValue = "SLPC active"
        } else {
            gpuTopFreqSub.stringValue = "req —"
        }
        gpuTopPowerValue.stringValue = havePower ? String(format: "%.1f W", gtW) : "— W"
        gpuTopPowerSub.stringValue = havePower ? String(format: "Pkg %.1f W", pkgW) : "Pkg —"
        gpuTopRangeValue.stringValue = "\(range.min)–\(range.max)"
        gpuTopRangeSub.stringValue = slpcActive ? "MHz · SLPC" : "MHz · HostRPS"

        if slpcActive { updateGucDetailLine() }
        syncProfileRow()
    }
}

MainActor.assumeIsolated {
    let delegate = AppDelegate()
    NSApplication.shared.delegate = delegate
    NSApplication.shared.run()
}
