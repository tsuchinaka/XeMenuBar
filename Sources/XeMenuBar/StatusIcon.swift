// Menu-bar status image renderer. SF Symbol images are tinted once and
// cached; AppDelegate only asks for a new image when the rendered key
// (style + metrics + texts) changes, so the 2 s tick does not redraw
// the menu bar when nothing moved.
import Cocoa

struct StatusValues {
    var cpuText = "—%"
    var gpuText = "—M"
    var gpuBusyText = "—%"
    var rc6Text = "—%"
    var wattsText = "—W"
    var tempText = "—°"
    var ramText = "—G"

    func text(for metric: StatusMetric) -> String {
        switch metric {
        case .cpu: return cpuText
        case .gpu: return gpuText
        case .gpuBusy: return gpuBusyText
        case .rc6: return rc6Text
        case .watts: return wattsText
        case .temp: return tempText
        case .ram: return ramText
        }
    }
}

enum StatusIconRenderer {
    private static var symbolCache: [String: NSImage] = [:]
    private static let font = NSFont.monospacedDigitSystemFont(ofSize: 9.0, weight: .semibold)
    private static var textAttrs: [NSAttributedString.Key: Any] {
        [.font: font, .foregroundColor: NSColor.black]
    }

    /// Black-filled template symbol, rendered once per symbol name.
    static func tintedSymbol(_ name: String) -> NSImage? {
        if let cached = symbolCache[name] { return cached }
        let cfg = NSImage.SymbolConfiguration(pointSize: 8.0, weight: .semibold)
        guard let base = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(cfg) else { return nil }
        let tinted = NSImage(size: base.size, flipped: false) { r in
            base.draw(in: r)
            NSColor.black.set()
            r.fill(using: .sourceAtop)
            return true
        }
        tinted.isTemplate = true
        symbolCache[name] = tinted
        return tinted
    }

    static func render(style: StatusStyle, primary: StatusMetric,
                       secondary: StatusMetric?, values: StatusValues) -> NSImage {
        var rows: [(symbol: String, text: String)] = [(primary.symbol, values.text(for: primary))]
        if style == .stacked || style == .textOnly || style == .iconsOnly,
           let secondary, secondary != primary {
            rows.append((secondary.symbol, values.text(for: secondary)))
        }

        let showIcon = style != .textOnly
        let showText = style != .iconsOnly
        let iconColW: CGFloat = showIcon ? 10 : 0
        let gap: CGFloat = (showIcon && showText) ? 2.5 : 0
        let leftPad: CGFloat = 3
        let rightPad: CGFloat = 3
        let height: CGFloat = 22

        var textWidth: CGFloat = 0
        var strings: [NSAttributedString] = []
        if showText {
            strings = rows.map { NSAttributedString(string: $0.text, attributes: textAttrs) }
            textWidth = strings.map { $0.size().width }.max() ?? 0
        }

        let minWidth: CGFloat = style == .iconsOnly ? 18 : (style == .compact ? 34 : 50)
        let width = max(minWidth, ceil(leftPad + iconColW + gap + textWidth + rightPad))
        let textX = leftPad + iconColW + gap

        let img = NSImage(size: NSSize(width: width, height: height), flipped: true) { _ in
            let twoRows = rows.count > 1
            for (i, row) in rows.enumerated() {
                let iconY: CGFloat = twoRows ? (i == 0 ? 1.5 : 11.0) : (height - 9.0) / 2
                let textY: CGFloat = twoRows ? (i == 0 ? 1.0 : 10.5) : (height - 9.0) / 2 - 0.5
                if showIcon, let sym = tintedSymbol(row.symbol) {
                    let aspect = sym.size.height > 0 ? sym.size.width / sym.size.height : 1.0
                    let drawH = min(9.0, 9.0)
                    let drawW = min(iconColW, drawH * aspect)
                    let dest = NSRect(x: leftPad + (iconColW - drawW) / 2,
                                      y: iconY, width: drawW, height: drawH)
                    sym.draw(in: dest, from: .zero, operation: .sourceOver,
                             fraction: 1.0, respectFlipped: true, hints: nil)
                }
                if showText {
                    strings[i].draw(at: NSPoint(x: textX, y: textY))
                }
            }
            return true
        }
        img.isTemplate = true
        return img
    }
}
