#if os(macOS)
import AlpineSimPoolCore
import SwiftUI

/// The outline of a device around its picture. The shape comes from the picture
/// itself, so every device fits; until there is one, the type gives a rough one.
struct DeviceFrame<Content: View>: View {
    let session: Session?
    let image: NSImage?
    var isSelected = false
    /// Corner radius of a phone's screen at this size.
    var corner: CGFloat = 22
    @ViewBuilder var content: Content

    private var ratio: CGFloat {
        if let size = image?.size, size.width > 0, size.height > 0 { return size.width / size.height }
        return session?.deviceType.hasPrefix("iPad") == true ? 0.75 : 0.46
    }

    var body: some View {
        let ratio = ratio
        // Phones have round corners; tablets and older phones hardly any.
        let radius = min(ratio, 1 / ratio) < 0.5 ? corner : corner * 0.36
        let gap = corner * 0.27
        let frame = RoundedRectangle(cornerRadius: radius + gap, style: .continuous)
        content
            .aspectRatio(ratio, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
            .padding(gap)
            .background(Alpine.card, in: frame)
            .overlay { frame.strokeBorder(Alpine.ink, lineWidth: isSelected ? 2 : 1).allowsHitTesting(false) }
    }
}

/// Every running simulator at once. A click opens one.
struct ScreensGrid: View {
    @Environment(DashboardModel.self) private var model

    private var sessions: [Session] { (model.fleet?.sessions ?? []).filter(\.booted) }

    var body: some View {
        if sessions.isEmpty {
            VStack(spacing: 10) {
                Text("Nothing running").font(Alpine.font(.semibold, 20)).tracking(-0.3)
                Text("Start a configuration to see its screen.").font(Alpine.font(.regular, 13)).foregroundStyle(Alpine.tertiary)
            }
        } else {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 132, maximum: 190), spacing: 18, alignment: .top)], spacing: 20) {
                    ForEach(sessions) { tile($0) }
                }
                .padding(4)
            }
        }
    }

    private func tile(_ session: Session) -> some View {
        let image = model.shots[session.id]?.image
        let status = DashboardView.status(of: session)
        return Button {
            model.selectedID = session.id
            model.showingAll = false
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                DeviceFrame(session: session, image: image, isSelected: session.id == model.selectedID, corner: 13) {
                    if let image { Image(nsImage: image).resizable() } else { Rectangle().fill(Alpine.track) }
                }
                .frame(height: 250, alignment: .bottomLeading)
                VStack(alignment: .leading, spacing: 3) {
                    StatusCode(word: status.word, tone: status.tone)
                    Text(session.deviceType).font(Alpine.font(.medium, 13))
                    Text(session.owner.isEmpty ? session.id : session.owner)
                        .font(Alpine.mono(11)).foregroundStyle(Alpine.tertiary).truncationMode(.middle)
                }
                .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Show \(session.id)")
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
    }
}
#endif
