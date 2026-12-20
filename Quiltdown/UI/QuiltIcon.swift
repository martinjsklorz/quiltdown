import AppKit
import SwiftUI

/// Quiltdown's own symbol: a page of text sewn together from snaps. A dashed seam runs
/// across the page and out past its edges. Drawn as a vector template image so it
/// behaves like an SF Symbol in the menu bar (tinted, crisp at any scale).
enum QuiltIcon {
    /// - Parameters:
    ///   - size: side of the square image in points.
    ///   - filled: solid page (active session) instead of an outline.
    static func image(size: CGFloat = 16, filled: Bool = false) -> NSImage {
        let image = NSImage(size: NSSize(width: size, height: size), flipped: true) { rect in
            draw(in: rect, filled: filled)
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Quiltdown"
        return image
    }

    private static func draw(in rect: CGRect, filled: Bool) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let u = rect.width / 16 // 16 × 16 design grid
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        ctx.setStrokeColor(NSColor.black.cgColor)
        ctx.setFillColor(NSColor.black.cgColor)

        let border = 1.25 * u
        let page = CGRect(x: 3 * u, y: 1 * u, width: 10 * u, height: 14 * u)
        let corner = 2.2 * u
        if filled {
            ctx.addPath(CGPath(roundedRect: page, cornerWidth: corner, cornerHeight: corner, transform: nil))
            ctx.fillPath()
        } else {
            ctx.setLineWidth(border)
            ctx.addPath(CGPath(roundedRect: page.insetBy(dx: border / 2, dy: border / 2),
                               cornerWidth: corner - border / 2, cornerHeight: corner - border / 2, transform: nil))
            ctx.strokePath()
        }

        // Inside the page: cut out of the solid page, or drawn on the outline.
        if filled { ctx.setBlendMode(.clear) }
        ctx.setLineWidth(1.15 * u)
        // One text line above the seam, one below.
        ctx.move(to: CGPoint(x: 5.6 * u, y: 4.6 * u)); ctx.addLine(to: CGPoint(x: 10.4 * u, y: 4.6 * u))
        ctx.move(to: CGPoint(x: 5.6 * u, y: 11.4 * u)); ctx.addLine(to: CGPoint(x: 9.2 * u, y: 11.4 * u))
        ctx.strokePath()
        // The seam inside the page: short stitches.
        ctx.setLineWidth(1.05 * u)
        ctx.setLineDash(phase: 0, lengths: [0.9 * u, 1.35 * u])
        ctx.move(to: CGPoint(x: 5.4 * u, y: 8 * u)); ctx.addLine(to: CGPoint(x: 11 * u, y: 8 * u))
        ctx.strokePath()
        ctx.setLineDash(phase: 0, lengths: [])
        ctx.setBlendMode(.normal)

        // The seam continues outside the page.
        ctx.setLineWidth(1.05 * u)
        ctx.move(to: CGPoint(x: 0.8 * u, y: 8 * u)); ctx.addLine(to: CGPoint(x: 1.6 * u, y: 8 * u))
        ctx.move(to: CGPoint(x: 14.4 * u, y: 8 * u)); ctx.addLine(to: CGPoint(x: 15.2 * u, y: 8 * u))
        ctx.strokePath()
    }
}
