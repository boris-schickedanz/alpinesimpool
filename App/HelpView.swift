#if os(macOS)
import AlpineSimPoolCore
import SwiftUI

/// The guide of the command line and of `pool_help`, to read. It is compiled in,
/// so it always describes the version that shows it.
struct HelpView: View {
    static let window = "help"

    private static let topics = AgentGuide.chapters
    @State private var topic = topics.first?.title ?? ""

    var body: some View {
        HStack(spacing: 0) {
            sidebar.frame(width: 210)
            Rule(vertical: true)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(topic).font(Alpine.font(.semibold, 20)).tracking(-0.3).accessibilityAddTraits(.isHeader)
                    ForEach(Array(blocks.enumerated()), id: \.offset) { HelpBlockView(block: $0.element) }
                }
                .padding(24)
                .frame(maxWidth: 680, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            // Every topic starts at its top.
            .id(topic)
        }
        .frame(minWidth: 720, minHeight: 440)
        .background(Alpine.background)
        .foregroundStyle(Alpine.ink)
        .tint(Alpine.good)
    }

    private var blocks: [HelpBlock] {
        HelpBlock.parse(Self.topics.first { $0.title == topic }?.text ?? "")
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(Self.topics, id: \.title) { row($0.title) }
                }
                .padding(.vertical, 8)
            }
            Rule()
            VStack(alignment: .leading, spacing: 8) {
                CopyButton(title: "Copy for Agents", text: AgentGuide.text())
                    .help("The whole guide, for CLAUDE.md or AGENTS.md")
                Text("Version \(AlpineSimPool.version)").font(Alpine.mono(11)).foregroundStyle(Alpine.tertiary).textSelection(.enabled)
            }
            .padding(14)
        }
    }

    private func row(_ title: String) -> some View {
        let selected = title == topic
        return Button { topic = title } label: {
            Text(title).font(Alpine.font(selected ? .semibold : .regular, 13)).lineLimit(1)
                .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
                .padding(.horizontal, 14)
                .background(selected ? Alpine.track : .clear)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// The little Markdown the guide uses.
private enum HelpBlock {
    case paragraph(String)
    case item(mark: String, String)
    case code(String)

    static func parse(_ text: String) -> [HelpBlock] {
        var blocks: [HelpBlock] = [], code: [String]?
        for line in text.components(separatedBy: "\n") {
            if line.hasPrefix("```") {
                if let lines = code { blocks.append(.code(lines.joined(separator: "\n"))) }
                code = code == nil ? [] : nil
            } else if code != nil {
                code?.append(line)
            } else if line.hasPrefix("- ") {
                blocks.append(.item(mark: "•", String(line.dropFirst(2))))
            } else if let dot = line.range(of: #"^[0-9]+\. "#, options: .regularExpression) {
                blocks.append(.item(mark: line[dot].trimmingCharacters(in: .whitespaces), String(line[dot.upperBound...])))
            } else if !line.isEmpty, !line.hasPrefix("#") {
                blocks.append(.paragraph(line))
            }
        }
        return blocks
    }
}

private struct HelpBlockView: View {
    let block: HelpBlock

    var body: some View {
        switch block {
        case .paragraph(let text):
            prose(text)
        case .item(let mark, let text):
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(mark).font(Alpine.font(.regular, 13)).foregroundStyle(Alpine.tertiary).frame(minWidth: 14, alignment: .trailing)
                prose(text)
            }
            .accessibilityElement(children: .combine)
        case .code(let text):
            let shape = RoundedRectangle(cornerRadius: 4, style: .continuous)
            ScrollView(.horizontal) {
                Text(text).font(Alpine.mono()).textSelection(.enabled).fixedSize().padding(10)
            }
            .background(Alpine.card, in: shape)
            .overlay { shape.strokeBorder(Alpine.border, lineWidth: 1).allowsHitTesting(false) }
        }
    }

    private func prose(_ text: String) -> some View {
        Text((try? AttributedString(markdown: text)) ?? AttributedString(text))
            .font(Alpine.font(.regular, 13)).lineSpacing(3)
            .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
    }
}

/// Help in the menu bar, with the usual shortcut.
struct HelpCommands: Commands {
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .help) {
            Button("AlpineSimPool Help") { openWindow(id: HelpView.window) }.keyboardShortcut("?")
        }
    }
}
#endif
