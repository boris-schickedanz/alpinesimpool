#if os(macOS)
import AppKit
import QuartzCore
import SwiftUI

/// A framebuffer source for a booted simulator. The default source is not
/// attached: Device Hub does not hand this process an IOSurface, and this
/// target does not link the private CoreSimulator framework.
protocol SimulatorFrameSource: AnyObject {
    func attach()
    func detach()
    func apply(to layer: CALayer)
    var isAttached: Bool { get }
}

final class UnattachedFrameSource: SimulatorFrameSource {
    func attach() {}
    func detach() {}
    func apply(to layer: CALayer) {}
    var isAttached: Bool { false }
}

struct IOSurfacePreviewView: NSViewRepresentable {
    var source: SimulatorFrameSource
    @Binding var showingSurface: Bool

    func makeNSView(context: Context) -> PreviewCanvasView {
        PreviewCanvasView()
    }

    func updateNSView(_ view: PreviewCanvasView, context: Context) {
        let attached = source.isAttached
        if attached, let layer = view.layer {
            source.apply(to: layer)
        }
        view.showingSurface = attached
        if showingSurface != attached {
            DispatchQueue.main.async { showingSurface = attached }
        }
    }
}

final class PreviewCanvasView: NSView {
    var showingSurface = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    override func draw(_ dirtyRect: NSRect) {
        let fill: NSColor = showingSurface ? .black : .clear
        fill.setFill()
        dirtyRect.fill()
    }
}
#endif
