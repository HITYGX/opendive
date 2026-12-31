import AppKit
import SwiftUI
struct SpeedSlider: View {
    @Binding var value: Double
    var accent: Color
    var isDark: Bool

    private let stops: [Double] = [0.0, 0.25, 0.5, 0.75, 1.0]
    @State private var isDragging = false
    @State private var dragValue: Double? = nil

    var body: some View {
        GeometryReader { geo in
            let trackHeight: CGFloat = 16
            let thumbSize: CGFloat = isDragging ? 19.5 : 18
            let dotSize: CGFloat = 3.5
            let centerY = geo.size.height / 2
            let inset: CGFloat = 9
            let usableWidth = max(1, geo.size.width - 18)
            let displayValue = min(max(dragValue ?? value, 0), 1)
            let thumbCenterX = inset + displayValue * usableWidth

            ZStack {
                // Chunky outer capsule track (restored thick pill style)
                Capsule()
                    .fill(isDark ? Color.white.opacity(0.14) : Color.black.opacity(0.10))
                    .overlay(
                        Capsule()
                            .stroke(isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.06), lineWidth: 0.8)
                    )
                    .frame(width: geo.size.width, height: trackHeight)
                    .position(x: geo.size.width / 2, y: centerY)

                if displayValue > 0.002 {
                    let activeWidth = min(geo.size.width, thumbCenterX + trackHeight / 2)
                    Capsule()
                        .fill(accent)
                        .frame(width: activeWidth, height: trackHeight)
                        .position(x: activeWidth / 2, y: centerY)
                }

                // 5 crisp stop dots embedded in the chunky track
                ForEach(stops, id: \.self) { stop in
                    let dotX = inset + stop * usableWidth
                    let isCovered = displayValue >= stop
                    Circle()
                        .fill(
                            isCovered
                                ? Color.white.opacity(0.50)
                                : (isDark ? Color.white.opacity(0.28) : Color.black.opacity(0.22))
                        )
                        .frame(width: dotSize, height: dotSize)
                        .position(x: dotX, y: centerY)
                }

                Circle()
                    .fill(Color.white)
                    .frame(width: thumbSize, height: thumbSize)
                    .shadow(color: .black.opacity(isDark ? 0.34 : 0.20), radius: isDragging ? 3.5 : 2, y: 0.5)
                    .position(x: thumbCenterX, y: centerY)
            }
            .animation(.spring(duration: 0.28, bounce: 0.16), value: value)
            .animation(.interactiveSpring(response: 0.20, dampingFraction: 0.82), value: isDragging)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { drag in
                        if !isDragging { isDragging = true }
                        let raw = min(max((drag.location.x - inset) / usableWidth, 0), 1)
                        dragValue = raw
                    }
                    .onEnded { drag in
                        let raw = min(max((drag.location.x - inset) / usableWidth, 0), 1)
                        let nearest = stops.min(by: { abs($0 - raw) < abs($1 - raw) }) ?? raw
                        isDragging = false
                        withAnimation(.spring(duration: 0.30, bounce: 0.16)) {
                            dragValue = nil
                            value = nearest
                        }
                    }
            )
        }
    }
}

struct AccentToggle: View {
    @Binding var isOn: Bool
    var accent: Color
    var isDark: Bool

    @State private var isPressed = false

    var body: some View {
        let trackWidth: CGFloat = 36
        let trackHeight: CGFloat = 20
        let knobHeight: CGFloat = 16
        let knobWidth: CGFloat = isPressed ? 20 : 16
        let maxOffset = (trackWidth - knobWidth) / 2 - 2
        let knobOffset: CGFloat = isOn ? maxOffset : -maxOffset

        ZStack {
            Capsule()
                .fill(isOn ? accent : (isDark ? Color(white: 0.25) : Color.black.opacity(0.16)))
                .frame(width: trackWidth, height: trackHeight)
                .animation(.easeInOut(duration: 0.22), value: isOn)

            Capsule()
                .fill(Color.white)
                .frame(width: knobWidth, height: knobHeight)
                .shadow(color: .black.opacity(isDark ? 0.28 : 0.18), radius: 1.5, y: 0.5)
                .offset(x: knobOffset)
                .animation(.spring(duration: 0.30, bounce: 0.18), value: isOn)
                .animation(.spring(duration: 0.18, bounce: 0.0), value: isPressed)
        }
        .frame(width: trackWidth, height: trackHeight)
        .contentShape(Capsule())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { _ in
                    if !isPressed { isPressed = true }
                }
                .onEnded { value in
                    isPressed = false
                    let hitBounds = CGRect(x: -10, y: -10, width: trackWidth + 20, height: trackHeight + 20)
                    if hitBounds.contains(value.location) {
                        isOn.toggle()
                    }
                }
        )
        .accessibilityAddTraits(.isButton)
        .accessibilityValue(isOn ? "On" : "Off")
        .accessibilityAction { isOn.toggle() }
    }
}

struct AccentSegmentedControl: View {
    var options: [(value: String, label: String)]
    @Binding var selection: String
    var accent: Color
    var isDark: Bool
    var itemWidth: CGFloat = 64
    @Namespace private var segNS

    var body: some View {
        HStack(spacing: 0) {
            ForEach(options, id: \.value) { option in
                let isSelected = selection == option.value
                Button {
                    withAnimation(.spring(duration: 0.28, bounce: 0.14)) {
                        selection = option.value
                    }
                } label: {
                    Text(option.label)
                        .font(.system(size: 12))
                        .foregroundStyle(
                            isSelected
                                ? Color.white
                                : (isDark ? Color.white.opacity(0.82) : Color.black.opacity(0.72))
                        )
                        .frame(width: itemWidth, height: 26)
                        .background {
                            if isSelected {
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(accent)
                                    .matchedGeometryEffect(id: "accentSegPill", in: segNS)
                            }
                        }
                        .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)
            }
        }
        .background(
            isDark ? Color(red: 0.205, green: 0.205, blue: 0.220) : Color.black.opacity(0.07),
            in: RoundedRectangle(cornerRadius: 6.5, style: .continuous)
        )
    }
}

struct AccentColorPickerControl: View {
    var id: String
    @Binding var openID: String?
    @Binding var customHex: String
    var defaultColor: Color
    var defaultHex: String
    var isDark: Bool
    var primaryText: Color
    var secondaryText: Color
    var pillSurface: Color
    var pillBorder: Color

    @AppStorage("appLanguage") private var appLanguage = "zh-CN"
    @State private var hexInput: String = ""
    @State private var hue: Double = 0.58
    @State private var saturation: Double = 0.96
    @State private var brightness: Double = 1.0

    private var isEnglish: Bool {
        switch appLanguage {
        case "en-US": return true
        case "zh-CN": return false
        default: return !(Locale.preferredLanguages.first?.lowercased().hasPrefix("zh") ?? true)
        }
    }

    private var isOpen: Bool { openID == id }
    private var activeColor: Color {
        customHex.isEmpty ? defaultColor : Color(hex: customHex, fallback: defaultColor)
    }

    var body: some View {
        let menuFill: Color = isDark ? Color(nsColor: NSColor(srgbRed: 34/255, green: 34/255, blue: 36/255, alpha: 0.98)) : Color.white
        let menuStroke: Color = isDark ? Color.white.opacity(0.11) : Color.black.opacity(0.09)

        HStack(spacing: 7) {
            Button {
                syncHSB(from: activeColor)
                withAnimation(.easeOut(duration: 0.14)) {
                    openID = isOpen ? nil : id
                }
            } label: {
                Circle()
                    .fill(activeColor)
                    .frame(width: 14, height: 14)
                    .overlay(Circle().stroke(Color.white.opacity(0.35), lineWidth: 1))
            }
            .buttonStyle(.plain)
            .help(isEnglish ? "Open color picker" : "打开调色盘")

            TextField(defaultHex, text: $hexInput)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .foregroundStyle(primaryText)
                .frame(width: 62)
                .onChange(of: hexInput) { _, newValue in
                    let cleaned = newValue.trimmingCharacters(in: CharacterSet.alphanumerics.inverted).uppercased()
                    if cleaned.count == 6, UInt64(cleaned, radix: 16) != nil {
                        let formatted = "#\(cleaned)"
                        if customHex.uppercased() != formatted {
                            customHex = formatted
                            syncHSB(from: Color(hex: formatted, fallback: defaultColor))
                        }
                    }
                }
                .onSubmit {
                    normalizeInput()
                }
        }
        .padding(.horizontal, 10)
        .frame(height: 28)
        .background(pillSurface, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).stroke(pillBorder, lineWidth: 1))
        .overlay(alignment: .bottomTrailing) {
            if isOpen {
                VStack(spacing: 10) {
                    // 2D Saturation x Brightness picker
                    GeometryReader { geo in
                        ZStack {
                            Color(hue: hue, saturation: 1, brightness: 1)
                            LinearGradient(colors: [.white, .clear], startPoint: .leading, endPoint: .trailing)
                            LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom)

                            Circle()
                                .fill(Color(hue: hue, saturation: saturation, brightness: brightness))
                                .frame(width: 14, height: 14)
                                .overlay(Circle().stroke(Color.white, lineWidth: 2))
                                .shadow(color: .black.opacity(0.4), radius: 2, y: 1)
                                .position(
                                    x: min(max(saturation, 0), 1) * geo.size.width,
                                    y: (1 - min(max(brightness, 0), 1)) * geo.size.height
                                )
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .stroke(Color.white.opacity(0.10), lineWidth: 0.8)
                        )
                        .gesture(
                            DragGesture(minimumDistance: 0)
                                .onChanged { drag in
                                    saturation = min(max(drag.location.x / max(1, geo.size.width), 0), 1)
                                    brightness = 1 - min(max(drag.location.y / max(1, geo.size.height), 0), 1)
                                    applyHSB()
                                }
                        )
                    }
                    .frame(width: 196, height: 122)

                    // Hue rainbow slider
                    GeometryReader { geo in
                        let thumbSize: CGFloat = 14
                        let usable = max(1, geo.size.width - thumbSize)
                        ZStack {
                            LinearGradient(
                                colors: [
                                    Color(hue: 0.0, saturation: 1, brightness: 1),
                                    Color(hue: 0.17, saturation: 1, brightness: 1),
                                    Color(hue: 0.33, saturation: 1, brightness: 1),
                                    Color(hue: 0.50, saturation: 1, brightness: 1),
                                    Color(hue: 0.67, saturation: 1, brightness: 1),
                                    Color(hue: 0.83, saturation: 1, brightness: 1),
                                    Color(hue: 1.0, saturation: 1, brightness: 1)
                                ],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                            .frame(height: 10)
                            .clipShape(Capsule())

                            Circle()
                                .fill(Color(hue: hue, saturation: 1, brightness: 1))
                                .frame(width: thumbSize, height: thumbSize)
                                .overlay(Circle().stroke(Color.white, lineWidth: 2))
                                .shadow(color: .black.opacity(0.35), radius: 2, y: 0.5)
                                .position(x: thumbSize / 2 + hue * usable, y: geo.size.height / 2)
                        }
                        .contentShape(Rectangle())
                        .gesture(
                            DragGesture(minimumDistance: 0)
                                .onChanged { drag in
                                    hue = min(max((drag.location.x - thumbSize / 2) / usable, 0), 1)
                                    applyHSB()
                                }
                        )
                    }
                    .frame(width: 196, height: 16)
                }
                .padding(11)
                .background(menuFill, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 13, style: .continuous)
                        .stroke(menuStroke, lineWidth: 1)
                )
                .shadow(color: Color.black.opacity(isDark ? 0.50 : 0.16), radius: 16, y: 6)
                .offset(y: -34)
                .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .bottomTrailing)))
                .onTapGesture {}
            }
        }
        .onAppear {
            hexInput = customHex.isEmpty ? defaultHex : customHex.uppercased()
            syncHSB(from: activeColor)
        }
        .onChange(of: defaultHex) { _, newDefault in
            if customHex.isEmpty { hexInput = newDefault }
        }
    }

    private func applyHSB() {
        let ns = NSColor(hue: hue, saturation: saturation, brightness: brightness, alpha: 1.0).usingColorSpace(.sRGB) ?? NSColor.systemBlue
        let hex = String(
            format: "#%02X%02X%02X",
            Int(round(ns.redComponent * 255)),
            Int(round(ns.greenComponent * 255)),
            Int(round(ns.blueComponent * 255))
        )
        customHex = hex
        hexInput = hex
    }

    private func syncHSB(from color: Color) {
        let ns = NSColor(color).usingColorSpace(.sRGB) ?? NSColor.systemBlue
        var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        ns.getHue(&h, saturation: &s, brightness: &b, alpha: &a)
        hue = Double(h)
        saturation = Double(s)
        brightness = Double(b)
    }

    private func normalizeInput() {
        let cleaned = hexInput.trimmingCharacters(in: CharacterSet.alphanumerics.inverted).uppercased()
        if cleaned.count == 6, UInt64(cleaned, radix: 16) != nil {
            let formatted = "#\(cleaned)"
            customHex = formatted
            hexInput = formatted
            syncHSB(from: Color(hex: formatted, fallback: defaultColor))
        } else {
            hexInput = customHex.isEmpty ? defaultHex : customHex.uppercased()
        }
    }
}


private struct DropdownScrollView<Content: View>: NSViewRepresentable {
    let content: Content
    let contentWidth: CGFloat
    let contentHeight: CGFloat
    let initialOffset: CGFloat

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.scrollerStyle = .overlay
        scroll.autohidesScrollers = true
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = NSEdgeInsetsZero
        let host = NSHostingView(rootView: AnyView(content.frame(width: contentWidth, height: contentHeight, alignment: .top)))
        host.sizingOptions = []
        host.safeAreaRegions = []
        host.frame = NSRect(x: 0, y: 0, width: contentWidth, height: contentHeight)
        scroll.documentView = host
        DispatchQueue.main.async {
            scroll.contentView.scroll(to: NSPoint(x: 0, y: initialOffset))
            scroll.reflectScrolledClipView(scroll.contentView)
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        if let host = scroll.documentView as? NSHostingView<AnyView> {
            host.rootView = AnyView(content.frame(width: contentWidth, height: contentHeight, alignment: .top))
            let newFrame = NSRect(x: 0, y: 0, width: contentWidth, height: contentHeight)
            if host.frame.size != newFrame.size {
                host.frame = newFrame
            }
        }
    }


}

struct OverlayScrollViewConfigurator: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        OverlayConfiguratorView()
    }
    func updateNSView(_ nsView: NSView, context: Context) {
        (nsView as? OverlayConfiguratorView)?.configureIfNeeded()
    }
    private final class OverlayConfiguratorView: NSView {
        private var configured = false
        override func viewDidMoveToSuperview() {
            super.viewDidMoveToSuperview()
            configured = false
            configureIfNeeded()
        }
        func configureIfNeeded() {
            guard !configured else { return }
            var current: NSView? = self
            while let parent = current?.superview {
                if let scrollView = parent as? NSScrollView {
                    scrollView.scrollerStyle = .overlay
                    scrollView.drawsBackground = false
                    scrollView.hasHorizontalScroller = false
                    configured = true
                    break
                }
                current = parent
            }
        }
    }
}

struct SidebarVisualEffectView: NSViewRepresentable {
    var isDark: Bool
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .sidebar
        view.blendingMode = .behindWindow
        view.state = .active
        view.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
        return view
    }
    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
    }
}

struct ColorModePreviewCard: View {
    var mode: String // "system", "light", "dark"
    var isSelected: Bool
    var accent: Color
    var isEnglish: Bool = false
    var action: () -> Void

    private let cardW: CGFloat = 68
    private let cardH: CGFloat = 46

    var body: some View {
        Button(action: action) {
            ZStack {
                if mode == "system" {
                    HStack(spacing: 0) {
                        miniWindow(isDarkCard: false)
                            .frame(width: cardW / 2, height: cardH, alignment: .leading)
                            .clipped()
                        miniWindow(isDarkCard: true)
                            .frame(width: cardW / 2, height: cardH, alignment: .leading)
                            .clipped()
                    }
                } else {
                    miniWindow(isDarkCard: mode == "dark")
                }
            }
            .frame(width: cardW, height: cardH)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(isSelected ? accent : Color.gray.opacity(0.30), lineWidth: isSelected ? 2 : 1)
            )
        }
        .buttonStyle(.plain)
        .help(mode == "system" ? (isEnglish ? "Follow system" : "跟随系统") : (mode == "light" ? (isEnglish ? "Light mode" : "浅色模式") : (isEnglish ? "Dark mode" : "深色模式")))
    }

    private func miniWindow(isDarkCard: Bool) -> some View {
        let outerBg = isDarkCard ? Color(red: 0.145, green: 0.145, blue: 0.155) : Color(red: 0.945, green: 0.945, blue: 0.955)
        let sidebarBg = isDarkCard ? Color(red: 0.22, green: 0.22, blue: 0.23) : Color(red: 0.975, green: 0.975, blue: 0.98)
        let contentBg = isDarkCard ? Color(red: 0.075, green: 0.075, blue: 0.082) : Color.white
        let border = isDarkCard ? Color.white.opacity(0.09) : Color.black.opacity(0.08)
        let lineSoft = isDarkCard ? Color.white.opacity(0.28) : Color.black.opacity(0.14)
        let lineAccent = accent.opacity(isDarkCard ? 0.95 : 0.85)

        return ZStack {
            outerBg
            HStack(spacing: 0) {
                VStack {
                    Image(systemName: "sparkles")
                        .font(.system(size: 5.5))
                        .foregroundStyle(lineSoft)
                        .padding(.top, 4.5)
                    Spacer()
                }
                .frame(width: 11)
                .background(sidebarBg)

                Rectangle().fill(border).frame(width: 0.5)

                VStack(alignment: .leading, spacing: 2.2) {
                    HStack {
                        Spacer()
                        RoundedRectangle(cornerRadius: 1).fill(lineAccent).frame(width: 17, height: 2)
                    }
                    RoundedRectangle(cornerRadius: 1).fill(lineSoft).frame(width: 22, height: 1.8)
                    RoundedRectangle(cornerRadius: 1).fill(lineSoft).frame(width: 15, height: 1.8)
                    RoundedRectangle(cornerRadius: 1).fill(lineSoft).frame(width: 26, height: 1.8)
                    VStack(alignment: .trailing, spacing: 1.8) {
                        RoundedRectangle(cornerRadius: 1).fill(lineAccent).frame(width: 24, height: 1.8)
                        RoundedRectangle(cornerRadius: 1).fill(lineAccent).frame(width: 14, height: 1.8)
                    }
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    Spacer(minLength: 1)
                    HStack {
                        Spacer()
                        Circle().fill(lineAccent).frame(width: 3.5, height: 3.5)
                    }
                    .padding(.horizontal, 2)
                    .frame(height: 6.5)
                    .overlay(Capsule().stroke(border, lineWidth: 0.7))
                }
                .padding(.horizontal, 4.5)
                .padding(.vertical, 3.5)
                .background(contentBg)
            }
            .clipShape(RoundedRectangle(cornerRadius: 5.5, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 5.5, style: .continuous).stroke(border, lineWidth: 0.6))
            .shadow(color: Color.black.opacity(isDarkCard ? 0.35 : 0.08), radius: 2, y: 1)
            .padding(6)
        }
        .frame(width: cardW, height: cardH)
    }
}

struct ModelFetchButton: View {
    var title: String
    var isFetching: Bool
    var isDark: Bool
    var primaryText: Color
    var secondaryText: Color
    var action: () -> Void

    @State private var isHovered = false

    var body: some View {
        let baseFill: Color = isDark ? Color.white.opacity(0.06) : Color.black.opacity(0.045)
        let hoverFill: Color = isDark ? Color.white.opacity(0.11) : Color.black.opacity(0.08)
        let baseBorder: Color = isDark ? Color.white.opacity(0.13) : Color.black.opacity(0.10)
        let hoverBorder: Color = isDark ? Color.white.opacity(0.22) : Color.black.opacity(0.16)

        Button(action: action) {
            HStack(spacing: 5) {
                if isFetching {
                    ProgressView()
                        .controlSize(.small)
                        .scaleEffect(0.62)
                        .frame(width: 11, height: 11)
                } else {
                    Image(systemName: "arrow.down.to.line")
                        .font(.system(size: 10.5))
                        .foregroundStyle(isHovered ? primaryText : secondaryText)
                }
                Text(title)
                    .font(.system(size: 12))
                    .foregroundStyle(primaryText)
                    .lineLimit(1)
            }
            .frame(width: 112, height: 28)
            .background(
                (isHovered && !isFetching) ? hoverFill : baseFill,
                in: RoundedRectangle(cornerRadius: 9, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .stroke((isHovered && !isFetching) ? hoverBorder : baseBorder, lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(isFetching)
        .opacity(isFetching ? 0.6 : 1.0)
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.12)) {
                isHovered = hovering
            }
        }
    }
}

struct CapsuleDropdown: View {
    var id: String
    @Binding var openID: String?
    var options: [(value: String, label: String)]
    @Binding var selection: String
    var isDark: Bool
    var primaryText: Color
    var secondaryText: Color
    var menuWidth: CGFloat = 152
    var buttonWidth: CGFloat = 104
    var visibleItemCount = 8

    @State private var hoveredValue: String? = nil

    private var isOpen: Bool { openID == id }
    private var currentLabel: String {
        options.first(where: { $0.value == selection })?.label ?? selection
    }

    var body: some View {
        let pillFill: Color = isDark ? Color.white.opacity(0.06) : Color.black.opacity(0.045)
        let pillStroke: Color = isDark ? Color.white.opacity(0.13) : Color.black.opacity(0.10)
        let menuFill: Color = isDark ? Color(nsColor: NSColor(srgbRed: 36/255, green: 36/255, blue: 38/255, alpha: 0.98)) : Color.white
        let menuStroke: Color = isDark ? Color.white.opacity(0.10) : Color.black.opacity(0.09)
        let itemHighlight: Color = isDark ? Color.white.opacity(0.11) : Color.black.opacity(0.06)
        let itemHighlightStroke: Color = isDark ? Color.white.opacity(0.07) : Color.black.opacity(0.05)

        let estimatedLabelWidth = options.map { option -> CGFloat in
            let chars = option.label.reduce(CGFloat(0)) { sum, ch in
                sum + (ch.isASCII ? 7.5 : 13.0)
            }
            return chars + 52
        }.max() ?? buttonWidth
        let resolvedMenuWidth = max(buttonWidth, min(menuWidth, ceil(estimatedLabelWidth)))

        Button {
            withAnimation(.easeOut(duration: 0.14)) {
                openID = isOpen ? nil : id
            }
        } label: {
            HStack(spacing: 6) {
                Text(currentLabel)
                    .font(.system(size: 12.5))
                    .lineLimit(1)
                    .foregroundStyle(primaryText)
                Spacer(minLength: 4)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9.5))
                    .foregroundStyle(secondaryText)
            }
            .padding(.horizontal, 12)
            .frame(width: buttonWidth, height: 28)
            .background(pillFill, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).stroke(pillStroke, lineWidth: 1))
            .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
        .buttonStyle(.plain)
        .onChange(of: isOpen) { _, open in
            if !open { hoveredValue = nil }
        }
        .overlay(alignment: .topTrailing) {
            if isOpen {
                let menuList = VStack(alignment: .leading, spacing: 0) {
                    ForEach(options, id: \.value) { option in
                        let isSelected = selection == option.value
                        let isHovered = hoveredValue == option.value
                        Button {
                            withAnimation(.easeOut(duration: 0.12)) {
                                selection = option.value
                                hoveredValue = nil
                                openID = nil
                            }
                        } label: {
                            HStack(spacing: 8) {
                                Text(option.label)
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(primaryText)
                                    .lineLimit(1)
                                Spacer(minLength: 8)
                                if isSelected {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 11))
                                        .foregroundStyle(primaryText)
                                }
                            }
                            .padding(.horizontal, 10)
                            .frame(height: 28)
                            .background(
                                isHovered ? itemHighlight : .clear,
                                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .stroke(isHovered ? itemHighlightStroke : .clear, lineWidth: 1)
                            )
                            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .id(option.value)
                        .onHover { hovering in
                            withAnimation(.easeOut(duration: 0.08)) {
                                hoveredValue = hovering ? option.value : (hoveredValue == option.value ? nil : hoveredValue)
                            }
                        }
                    }
                }

                Group {
                    if options.count > visibleItemCount {
                        let selectedIndex = options.firstIndex(where: { $0.value == selection }) ?? 0
                        let firstVisibleIndex = min(
                            max(0, selectedIndex - visibleItemCount / 2),
                            options.count - visibleItemCount
                        )
                        DropdownScrollView(
                            content: menuList,
                            contentWidth: resolvedMenuWidth - 8,
                            contentHeight: CGFloat(options.count) * 28,
                            initialOffset: CGFloat(firstVisibleIndex) * 28
                        )
                        .frame(height: CGFloat(visibleItemCount) * 28)
                    } else {
                        menuList
                    }
                }
                .padding(4)
                .frame(width: resolvedMenuWidth)
                .background(menuFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(menuStroke, lineWidth: 1)
                )
                .shadow(color: Color.black.opacity(isDark ? 0.48 : 0.14), radius: 14, y: 6)
                .offset(y: 32)
                .transition(.opacity)
            }
        }
    }
}

struct KeyCapBadge: View {
    var keys: [String]
    var isDark: Bool

    var body: some View {
        HStack(spacing: 4) {
            ForEach(keys, id: \.self) { key in
                Text(key)
                    .font(.system(size: 11.5))
                    .foregroundStyle(isDark ? Color(white: 0.84) : Color(white: 0.24))
                    .padding(.horizontal, 7)
                    .frame(minWidth: 24, minHeight: 22)
                    .background(
                        isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.06),
                        in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .stroke(isDark ? Color.white.opacity(0.10) : Color.black.opacity(0.08), lineWidth: 1)
                    )
            }
        }
    }
}

struct SettingsPanel<Content: View>: View {
    var surface: Color = .clear
    var border: Color = .clear
    @ViewBuilder var content: Content
    var body: some View {
        content
    }
}

struct SettingsRow<Control: View>: View {
    var title: String
    var detail: String
    var primary: Color = .primary
    var secondary: Color = .secondary
    @ViewBuilder var control: Control
    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.system(size: 13))
                    .foregroundStyle(primary)
                    .lineLimit(1)
                if !detail.isEmpty {
                    Text(smallCopy(detail))
                        .font(.system(size: 11.5))
                        .foregroundStyle(secondary)
                        .lineSpacing(1.5)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 12)
            control
        }
        .frame(height: 64)
    }
}

func smallCopy(_ text: String) -> String {
    text
        .replacingOccurrences(of: "。", with: "，")
        .replacingOccurrences(of: "；", with: "，")
        .trimmingCharacters(in: CharacterSet(charactersIn: "，。.!！?？;"))
}

struct PermissionRow: View {
    var title: String
    var detail: String
    var granted: Bool
    var action: String
    var isEnglish: Bool = false
    var primary: Color = .primary
    var secondary: Color = .secondary
    var onOpen: () -> Void
    var body: some View {
        SettingsRow(title: title, detail: detail, primary: primary, secondary: secondary) {
            HStack(alignment: .firstTextBaseline, spacing: 16) {
                Text(granted ? (isEnglish ? "Authorized" : "已授权") : (isEnglish ? "Not authorized" : "未授权"))
                    .font(.system(size: 12))
                    .lineLimit(1)
                    .foregroundStyle(granted ? Color(red: 0.16, green: 0.72, blue: 0.50) : Color.red)
                    .frame(width: 90, height: 28, alignment: .trailing)
                Button(action: onOpen) {
                    Text(action)
                        .font(.system(size: 12))
                        .foregroundStyle(primary)
                        .lineLimit(1)
                        .frame(height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PermissionActionStyle())
            }
        }
    }
}

private struct PermissionActionStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.6 : 1)
    }
}
