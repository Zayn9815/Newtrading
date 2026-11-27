import SwiftUI
import QXSignalEngine

// MARK: - Confluence QX Color & Surface Palette

public struct QXPalette: Sendable {
    public let canvas: Color
    public let surface: Color
    public let elevated: Color
    public let border: Color
    public let primaryInk: Color
    public let secondaryInk: Color
    public let tertiaryInk: Color

    public let callGreen: Color
    public let putRed: Color
    public let goldAccent: Color
    public let warnAmber: Color
    public let mutedSlate: Color

    public static func resolve(
        colorScheme: ColorScheme,
        usePureBlackAMOLED: Bool = false,
        useColorBlindSafe: Bool = false
    ) -> QXPalette {
        let isLight = (colorScheme == .light)
        let callColor: Color = useColorBlindSafe
            ? (isLight ? Color(qxHex: 0x0072B2) : Color(qxHex: 0x56B4E9))
            : (isLight ? Color(qxHex: 0x15803D) : Color(qxHex: 0x10B981))
        let putColor: Color = useColorBlindSafe
            ? (isLight ? Color(qxHex: 0xD55E00) : Color(qxHex: 0xFB923C))
            : (isLight ? Color(qxHex: 0xB91C1C) : Color(qxHex: 0xEF4444))
        let gold: Color = isLight ? Color(qxHex: 0x946D16) : Color(qxHex: 0xDEB853)
        let amber: Color = isLight ? Color(qxHex: 0xB45309) : Color(qxHex: 0xF59E0B)
        let slate: Color = isLight ? Color(qxHex: 0x475569) : Color(qxHex: 0x94A3B8)

        if isLight {
            return QXPalette(
                canvas: Color(qxHex: 0xF4F5F7),
                surface: Color(qxHex: 0xFFFFFF),
                elevated: Color(qxHex: 0xEEF1F6),
                border: Color.black.opacity(0.08),
                primaryInk: Color(qxHex: 0x090D16),
                secondaryInk: Color(qxHex: 0x4B5563),
                tertiaryInk: Color(qxHex: 0x6B7280),
                callGreen: callColor,
                putRed: putColor,
                goldAccent: gold,
                warnAmber: amber,
                mutedSlate: slate
            )
        }

        if usePureBlackAMOLED {
            return QXPalette(
                canvas: Color(qxHex: 0x000000),
                surface: Color(qxHex: 0x0E1116),
                elevated: Color(qxHex: 0x161B24),
                border: Color.white.opacity(0.10),
                primaryInk: Color(qxHex: 0xFFFFFF),
                secondaryInk: Color(qxHex: 0x94A3B8),
                tertiaryInk: Color(qxHex: 0x64748B),
                callGreen: callColor,
                putRed: putColor,
                goldAccent: gold,
                warnAmber: amber,
                mutedSlate: slate
            )
        }

        return QXPalette(
            canvas: Color(qxHex: 0x0B0D11),
            surface: Color(qxHex: 0x13161C),
            elevated: Color(qxHex: 0x1A1E26),
            border: Color.white.opacity(0.10),
            primaryInk: Color(qxHex: 0xF8FAFC),
            secondaryInk: Color(qxHex: 0x9CA7BA),
            tertiaryInk: Color(qxHex: 0x677287),
            callGreen: callColor,
            putRed: putColor,
            goldAccent: gold,
            warnAmber: amber,
            mutedSlate: slate
        )
    }

    public func color(for direction: TradeDirection?) -> Color {
        switch direction {
        case .call: return callGreen
        case .put: return putRed
        case .none: return mutedSlate
        }
    }

    public func color(for verdict: SignalVerdict) -> Color {
        switch verdict {
        case .strong(let dir): return color(for: dir)
        case .weak: return warnAmber
        case .noTrade: return mutedSlate
        }
    }
}

public extension Color {
    init(qxHex: UInt32, opacity: Double = 1.0) {
        let r = Double((qxHex & 0xFF0000) >> 16) / 255.0
        let g = Double((qxHex & 0x00FF00) >> 8) / 255.0
        let b = Double(qxHex & 0x0000FF) / 255.0
        self.init(.sRGB, red: r, green: g, blue: b, opacity: opacity)
    }
}

// MARK: - Liquid Glass Surface (iOS 17+ Material + Specular Border, Zero Animated Blur over WKWebView)

public struct QXLiquidGlassModifier: ViewModifier {
    let cornerRadius: CGFloat
    let accentBorder: Color?

    public func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            content
                .glassEffect(.regular, in: shape)
                .overlay(
                    shape.strokeBorder(
                        accentBorder ?? Color.white.opacity(0.22),
                        lineWidth: accentBorder != nil ? 1.0 : 0.5
                    )
                )
        } else {
            fallbackGlass(content: content, shape: shape)
        }
        #else
        fallbackGlass(content: content, shape: shape)
        #endif
    }

    private func fallbackGlass(content: Content, shape: RoundedRectangle) -> some View {
        content
            .background(
                shape
                    .fill(.ultraThinMaterial)
                    .shadow(color: Color.black.opacity(0.28), radius: 10, x: 0, y: 4)
            )
            .overlay(
                shape.strokeBorder(
                    accentBorder ?? Color.white.opacity(0.22),
                    lineWidth: accentBorder != nil ? 1.0 : 0.5
                )
            )
    }
}

public extension View {
    func qxLiquidGlass(cornerRadius: CGFloat = 16, accentBorder: Color? = nil) -> some View {
        modifier(QXLiquidGlassModifier(cornerRadius: cornerRadius, accentBorder: accentBorder))
    }
}

// MARK: - Wrapping Flow Layout for Context Pills

public struct QXFlowLayout: Layout {
    public var horizontalSpacing: CGFloat
    public var verticalSpacing: CGFloat

    public init(horizontalSpacing: CGFloat = 6, verticalSpacing: CGFloat = 6) {
        self.horizontalSpacing = horizontalSpacing
        self.verticalSpacing = verticalSpacing
    }

    public func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .greatestFiniteMagnitude
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var totalWidth: CGFloat = 0

        for subview in subviews {
            let sz = subview.sizeThatFits(.unspecified)
            if x > 0 && x + sz.width > maxWidth {
                x = 0
                y += rowHeight + verticalSpacing
                rowHeight = 0
            }
            totalWidth = max(totalWidth, x + sz.width)
            x += sz.width + horizontalSpacing
            rowHeight = max(rowHeight, sz.height)
        }
        return CGSize(width: proposal.width ?? totalWidth, height: y + rowHeight)
    }

    public func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let sz = subview.sizeThatFits(.unspecified)
            if x > bounds.minX && x + sz.width > bounds.maxX {
                x = bounds.minX
                y += rowHeight + verticalSpacing
                rowHeight = 0
            }
            subview.place(
                at: CGPoint(x: x, y: y),
                proposal: ProposedViewSize(width: min(sz.width, bounds.width), height: sz.height)
            )
            x += sz.width + horizontalSpacing
            rowHeight = max(rowHeight, sz.height)
        }
    }
}

// MARK: - Formatting Helpers

public enum QXFormatters {
    public static func expiryLabel(_ seconds: Int) -> String {
        if seconds % 60 == 0 {
            return "\(seconds / 60)m"
        }
        return "\(seconds)s"
    }

    public static func pipsToString(_ pips: Int64, decimals: Int) -> String {
        guard pips != 0 else { return "—" }
        let scale = pow(10.0, Double(max(0, min(8, decimals))))
        let val = Double(pips) / scale
        return String(format: "%.\(decimals)f", val)
    }
}
