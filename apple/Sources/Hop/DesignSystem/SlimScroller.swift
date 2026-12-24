import AppKit
import SwiftUI

/// Draw a narrow thumb, retaining AppKit's original mouse target and scroll behavior.
final class SlimScroller: NSScroller {
    override class var isCompatibleWithOverlayScrollers: Bool { true }

    var thumb: NSRect {
        let knob = rect(for: .knob)
        let width = min(5, knob.width)
        return NSRect(x: (knob.midX - width / 2).rounded(), y: knob.minY, width: width, height: knob.height)
    }

    override func drawKnobSlot(in slotRect: NSRect, highlight flag: Bool) {}
    override func draw(_ dirtyRect: NSRect) { drawKnob() }

    override func drawKnob() {
        let box = thumb
        guard !box.isEmpty else { return }
        NSColor.labelColor.withAlphaComponent(hitPart == .knob ? 0.6 : 0.38).setFill()
        NSBezierPath(roundedRect: box, xRadius: box.width / 2, yRadius: box.width / 2).fill()
    }
}

/// Install from inside a SwiftUI scroll view without changing the system scroll preference.
struct SidebarScroller: NSViewRepresentable {
    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ nsView: Probe, context: Context) {}

    final class Probe: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil, let scroll = enclosingScrollView, !(scroll.verticalScroller is SlimScroller) else { return }
            scroll.scrollerStyle = .overlay
            scroll.verticalScroller = SlimScroller()
        }
    }
}
