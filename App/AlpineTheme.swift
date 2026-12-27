#if os(macOS)
import AppKit
import CoreText
import SwiftUI

private extension NSColor {
    convenience init(hex: UInt32) {
        self.init(
            srgbRed: CGFloat(hex >> 16 & 0xFF) / 255,
            green: CGFloat(hex >> 8 & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: 1
        )
    }
}

/// The Alpine design tokens. Every color and font of the app comes from here.
///
/// Red (`accentFill`) only ever means "do this", on one button per screen.
/// Ink is quantity or a control, ice blue is good, ochre is watch, rust is an
/// error. A status never relies on its color alone: it also has a word.
enum Alpine {
    /// Light, dark, and both again for Increase Contrast.
    private static func color(_ light: UInt32, _ dark: UInt32, _ lightContrast: UInt32, _ darkContrast: UInt32) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            switch appearance.bestMatch(from: [.aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua]) {
            case .darkAqua: return NSColor(hex: dark)
            case .accessibilityHighContrastAqua: return NSColor(hex: lightContrast)
            case .accessibilityHighContrastDarkAqua: return NSColor(hex: darkContrast)
            default: return NSColor(hex: light)
            }
        })
    }

    static let background = color(0xF7F8FA, 0x0F141A, 0xF7F8FA, 0x0F141A)
    static let card = color(0xFFFFFF, 0x161E27, 0xFFFFFF, 0x161E27)
    static let border = color(0xD6DCE4, 0x2A3541, 0xA3AEBB, 0x4A5562)
    static let separator = color(0xEEF1F5, 0x222C37, 0xD6DCE4, 0x34404D)
    /// The empty part of a bar, and the fill of a selected row.
    static let track = color(0xEEF1F5, 0x222C37, 0xD6DCE4, 0x2A3541)
    static let ink = color(0x18212B, 0xE9EDF2, 0x000000, 0xFFFFFF)
    static let secondary = color(0x526071, 0x9AA6B4, 0x3F4B59, 0xBAC4CF)
    static let tertiary = color(0x606C7A, 0x8592A1, 0x4A5562, 0xA3AEBB)
    static let accentFill = color(0xB52B35, 0xCC3842, 0x9A1F2A, 0xF47C84)
    static let onAccent = color(0xFFFFFF, 0xFFFFFF, 0xFFFFFF, 0x0F141A)
    static let good = color(0x2F6690, 0x6FA3CF, 0x234F70, 0x9CC2E3)
    static let watch = color(0x8F6A1E, 0xD9A54A, 0x7A5814, 0xE8BE72)
    static let limit = color(0x9C3F12, 0xE57A2E, 0x7E300C, 0xF29A5C)
    /// Marks and switches only: too faint for text.
    static let mist = color(0x7D8A99, 0x6E7B8A, 0x5F6B79, 0x8C98A6)

    enum Face: String, CaseIterable {
        case regular = "InstrumentSans-Regular"
        case medium = "InstrumentSans-Regular_Medium"
        case semibold = "InstrumentSans-Regular_SemiBold"
    }

    /// Titles, labels and buttons.
    static func font(_ face: Face, _ size: CGFloat) -> Font {
        .custom(face.rawValue, size: size)
    }

    /// Machine data: ids, sizes, times, commands and log lines.
    static func mono(_ size: CGFloat = 12, _ weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight, design: .monospaced)
    }

    /// SwiftPM puts the bundle next to the binary, install-app.sh into
    /// Contents/Resources. Bundle.module would trap where it finds neither;
    /// the app also works without its font and logo.
    private static func resource(_ name: String, _ type: String, in folder: String) -> URL? {
        for root in [Bundle.main.resourceURL, Bundle.main.bundleURL].compactMap({ $0 }) {
            let bundle = Bundle(url: root.appendingPathComponent("AlpineSimPool_AlpineSimPoolApp.bundle"))
            if let url = bundle?.url(forResource: name, withExtension: type, subdirectory: folder) { return url }
        }
        return nil
    }

    static func registerFonts() {
        guard let url = resource("InstrumentSans", "ttf", in: "Fonts") else { return }
        CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
    }

    static let logo = resource("AlpineIntelligence", "png", in: "Images").flatMap { NSImage(contentsOf: $0) }
}

struct AlpineButtonStyle: ButtonStyle {
    var isPrimary = false
    var compact = false
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 4, style: .continuous)
        configuration.label
            .font(Alpine.font(isPrimary ? .semibold : .medium, compact ? 12 : 13))
            .lineLimit(1)
            .fixedSize()
            .foregroundStyle(isPrimary ? Alpine.onAccent : configuration.role == .destructive ? Alpine.limit : Alpine.ink)
            .padding(.horizontal, compact ? 8 : 14)
            .frame(minHeight: compact ? 22 : 28)
            .background(isPrimary ? Alpine.accentFill : .clear, in: shape)
            .overlay { shape.strokeBorder(isPrimary ? .clear : Alpine.ink, lineWidth: 1) }
            .contentShape(Rectangle())
            .opacity(isEnabled ? (configuration.isPressed ? 0.7 : 1) : 0.4)
    }
}

extension View {
    /// The small uppercase label of a panel, field or column. Only the display
    /// is uppercase; VoiceOver reads the string as written.
    func alpineLabel() -> some View {
        font(Alpine.font(.semibold, 11)).textCase(.uppercase).tracking(0.88).foregroundStyle(Alpine.tertiary).lineLimit(1)
    }

    func alpineField() -> some View {
        let shape = RoundedRectangle(cornerRadius: 4, style: .continuous)
        return textFieldStyle(.plain).padding(.horizontal, 10).frame(minHeight: 28)
            .background(Alpine.card, in: shape)
            .overlay { shape.strokeBorder(Alpine.ink, lineWidth: 1).allowsHitTesting(false) }
    }
}

/// One line of a form: what it is on the left, its control on the right.
struct FormRow<Control: View>: View {
    let title: String
    var detail = ""
    @ViewBuilder var control: Control

    init(_ title: String, detail: String = "", @ViewBuilder control: () -> Control) {
        self.title = title
        self.detail = detail
        self.control = control()
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(Alpine.font(.regular, 13)).accessibilityHidden(detail.isEmpty)
                    if !detail.isEmpty {
                        Text(detail).font(Alpine.font(.regular, 12)).foregroundStyle(Alpine.secondary)
                            .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    }
                }
                Spacer(minLength: 12)
                control
            }
            .padding(.vertical, detail.isEmpty ? 0 : 8)
            .frame(minHeight: 40)
            Rule(color: Alpine.separator)
        }
    }
}

struct FormNote: View {
    let text: String
    var tone = Alpine.secondary

    init(_ text: String, tone: Color = Alpine.secondary) {
        self.text = text
        self.tone = tone
    }

    var body: some View {
        Text(text).font(Alpine.font(.regular, 12)).foregroundStyle(tone)
            .fixedSize(horizontal: false, vertical: true).textSelection(.enabled).padding(.top, 8)
    }
}

/// A command to paste into a terminal.
struct CommandBox: View {
    let command: String

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 4, style: .continuous)
        HStack(spacing: 8) {
            Text(command).font(Alpine.mono()).textSelection(.enabled).lineLimit(1).truncationMode(.middle).help(command)
            Spacer(minLength: 4)
            CopyButton(title: "Copy", text: command)
        }
        .padding(.leading, 10).padding(.trailing, 5).frame(minHeight: 32)
        .background(Alpine.card, in: shape)
        .overlay { shape.strokeBorder(Alpine.border, lineWidth: 1).allowsHitTesting(false) }
    }
}

struct CopyButton: View {
    let title: String
    let text: String
    @State private var copied = false

    var body: some View {
        Button(copied ? "Copied" : title) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            copied = true
        }
        .buttonStyle(AlpineButtonStyle(compact: true))
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(2))
            copied = false
        }
    }
}

/// A 1 pt line between panels or rows.
struct Rule: View {
    var color = Alpine.border
    var vertical = false

    var body: some View {
        Rectangle().fill(color).frame(width: vertical ? 1 : nil, height: vertical ? nil : 1).accessibilityHidden(true)
    }
}

/// A state as a square and a word.
struct StatusCode: View {
    let word: String
    let tone: Color
    var filled = true

    var body: some View {
        HStack(spacing: 5) {
            StatusCell(tone: tone, filled: filled, size: 7)
            Text(word).font(Alpine.mono(11, .semibold)).foregroundStyle(tone)
        }
        .accessibilityElement(children: .combine)
    }
}

struct StatusCell: View {
    let tone: Color
    var filled = true
    var size: CGFloat = 10

    var body: some View {
        Rectangle()
            .fill(filled ? tone : .clear)
            .overlay { Rectangle().strokeBorder(tone, lineWidth: 1) }
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

struct AlpineSegments<Value: Hashable>: View {
    let title: String
    let options: [(value: Value, label: String)]
    @Binding var selection: Value
    var height: CGFloat = 28

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 4, style: .continuous)
        HStack(spacing: 0) {
            ForEach(options, id: \.value) { option in
                let isSelected = option.value == selection
                Button { selection = option.value } label: {
                    HStack(spacing: 4) {
                        if isSelected { Image(systemName: "checkmark").font(.system(size: 9, weight: .bold)) }
                        Text(option.label).lineLimit(1)
                    }
                    .font(Alpine.font(.medium, 12))
                    .foregroundStyle(Alpine.ink)
                    .padding(.horizontal, 8)
                    .frame(maxWidth: .infinity, minHeight: height)
                    .background(isSelected ? Alpine.track : .clear)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .background(Alpine.card, in: shape)
        .clipShape(shape)
        .overlay { shape.strokeBorder(Alpine.ink, lineWidth: 1).allowsHitTesting(false) }
        .accessibilityRepresentation {
            Picker(title, selection: $selection) {
                ForEach(options, id: \.value) { Text($0.label).tag($0.value) }
            }
        }
    }
}

/// A pop-up menu that looks like a field.
struct AlpineMenu<Value: Hashable>: View {
    let title: String
    let options: [(value: Value, label: String)]
    @Binding var selection: Value

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 4, style: .continuous)
        let current = options.first { $0.value == selection }?.label ?? ""
        Menu {
            Picker(title, selection: $selection) {
                ForEach(options, id: \.value) { Text($0.label).tag($0.value) }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            HStack(spacing: 8) {
                Text(current).font(Alpine.font(.medium, 13)).lineLimit(1)
                Spacer(minLength: 4)
                Image(systemName: "chevron.up.chevron.down").font(.system(size: 9, weight: .semibold))
            }
            .foregroundStyle(Alpine.ink)
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: 28)
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .background(Alpine.card, in: shape)
        .overlay { shape.strokeBorder(Alpine.ink, lineWidth: 1).allowsHitTesting(false) }
        .accessibilityLabel(title)
        .accessibilityValue(current)
    }
}

struct CompanyLogo: View {
    let size: CGFloat

    var body: some View {
        if let logo = Alpine.logo {
            Image(nsImage: logo).resizable().interpolation(.high).scaledToFit().frame(width: size, height: size)
                .accessibilityLabel("Alpine Intelligence")
        }
    }
}

/// The contour lines of a map, the one ornament of the theme.
struct ContourLines: View {
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        ContourShape()
            .stroke(Color(nsColor: NSColor(hex: scheme == .dark ? 0x9AA6B4 : 0x526071)).opacity(scheme == .dark ? 0.12 : 0.16), lineWidth: 0.75)
            .frame(width: 300, height: 200)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

private struct ContourShape: Shape {
    func path(in rect: CGRect) -> Path {
        let side = min(rect.width, rect.height)
        let center = CGPoint(x: rect.minX + rect.width * 0.62, y: rect.minY + rect.height * 0.42)
        var path = Path()
        for ring in 0 ..< 7 {
            let radius = side * (0.07 + 0.075 * Double(ring))
            let phase = Double(ring)
            for step in 0 ... 48 {
                let angle = Double(step) / 48 * 2 * .pi
                let wave = 1 + 0.10 * sin(2 * angle + 0.7 + phase * 0.25) + 0.05 * sin(3 * angle + 0.91) + 0.03 * sin(5 * angle + phase * 0.4)
                let point = CGPoint(x: center.x + radius * wave * cos(angle) * 1.25, y: center.y + radius * wave * sin(angle))
                if step == 0 { path.move(to: point) } else { path.addLine(to: point) }
            }
            path.closeSubpath()
        }
        return path
    }
}
#endif
