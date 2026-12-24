import CoreGraphics
import Foundation

/// One screenshot taken by the user during a session.
struct Snap: Identifiable {
    enum Status: Equatable {
        /// Stitch check against the previous snap is still running.
        case checking
        /// First snap of the session.
        case first
        /// Stitched onto the previous snap.
        case stitched(StitchMatch)
        /// Did not overlap the previous snap: starts a new page.
        case newPage(NoOverlapReason)
        /// Another snap of the page shows all of it, so it adds nothing to the output.
        case covered

        var isStitched: Bool {
            switch self {
            case .stitched, .covered: return true
            default: return false
            }
        }
        var startsPage: Bool {
            switch self {
            case .first, .newPage: return true
            default: return false
            }
        }
    }

    let id = UUID()
    let image: CGImage
    let hash: PerceptualHash?
    var thumbnail: CGImage?
    let capturedAt = Date()
    var status: Status = .checking
    /// Where the snap sits in the scrolled document; nil until it was matched.
    var placement: Placement?
    /// Why the snap matched none of the earlier snaps (it then starts a new page).
    var pageReason: NoOverlapReason?
    /// OCR result, read in the background as soon as the snap arrives. nil = not read yet.
    var ocr: [PositionedBlock]?
    var ocrFailed = false
    /// The snap was read, but nothing was found in it.
    var hasNoText: Bool { ocr?.isEmpty == true }
}

extension Snap {
    /// Snaps that show nothing new: another snap of the same page covers their whole area
    /// (of two equal ones, the later). They must not take part in stitching, because a pair
    /// cut assumes that the lower snap continues below the upper one.
    static func coveredIDs(in snaps: [Snap], tolerance: Int = 4) -> Set<UUID> {
        func area(_ s: Snap) -> (page: Int, x0: Int, x1: Int, y0: Int, y1: Int)? {
            s.placement.map { ($0.page, $0.x, $0.x + s.image.width, $0.y, $0.y + s.image.height) }
        }
        var covered = Set<UUID>()
        for s in snaps.sorted(by: { $0.capturedAt > $1.capturedAt }) { // newest first: it loses a tie
            guard let a = area(s) else { continue }
            if snaps.contains(where: { o in
                guard o.id != s.id, !covered.contains(o.id), let b = area(o), a.page == b.page else { return false }
                return a.x0 >= b.x0 - tolerance && a.x1 <= b.x1 + tolerance && a.y0 >= b.y0 - tolerance && a.y1 <= b.y1 + tolerance
            }) { covered.insert(s.id) }
        }
        return covered
    }
}

/// Position of a snap in document coordinates (device pixels). Snaps that overlap
/// share a `page`; `y`/`x` are relative to the page's first snap and may be negative
/// when the user scrolled up.
struct Placement: Equatable {
    let page: Int
    let y: Int
    let x: Int
}

/// A vertical strip cut from one snap.
struct PageSegment {
    let snapID: UUID
    let image: CGImage
    /// Rows `top..<bottom` of the snap, in device pixels.
    var top: Int
    var bottom: Int
    /// Horizontal position of the snap's left edge on the page. Snaps taken with
    /// different regions sit at different positions; gaps are filled with white.
    var x: Int = 0
}

/// A run of stitched snaps that becomes one tall image.
struct Page {
    var segments: [PageSegment]

    var width: Int { segments.map { $0.x + $0.image.width }.max() ?? 0 }
    var height: Int { segments.reduce(0) { $0 + max(0, $1.bottom - $1.top) } }

    /// Builds pages from the session's snaps using their stitch results.
    static func build(from snaps: [Snap]) -> [Page] {
        var pages: [Page] = []
        for snap in snaps {
            if snap.status == .covered { continue }
            let full = PageSegment(snapID: snap.id, image: snap.image, top: 0, bottom: snap.image.height)
            switch snap.status {
            case let .stitched(match):
                guard var page = pages.popLast(), var last = page.segments.popLast() else {
                    pages.append(Page(segments: [full]))
                    continue
                }
                // Never cut above where the previous segment already starts.
                let cutPrev = min(last.bottom, max(match.cutInPrevious, last.top))
                let cutCur = max(0, min(snap.image.height, cutPrev - match.offset))
                last.bottom = cutPrev
                let x = last.x + match.xOffset
                if last.bottom > last.top { page.segments.append(last) }
                page.segments.append(PageSegment(snapID: snap.id, image: snap.image, top: cutCur,
                                                 bottom: snap.image.height, x: x))
                pages.append(page)
            default:
                pages.append(Page(segments: [full]))
            }
        }
        // Shift each page so its leftmost snap starts at x = 0.
        return pages.map { page in
            let minX = page.segments.map(\.x).min() ?? 0
            var page = page
            for i in page.segments.indices { page.segments[i].x -= minX }
            return page
        }
    }

    func render() -> CGImage? { Self.compose(segments, width: width) }

    /// Stacks pages into one image, separated by a light gray band so it's clear
    /// where unconnected parts start.
    static func combine(_ pages: [Page], gap: Int = 32) -> CGImage? {
        let images = pages.compactMap { $0.render() }
        guard images.count > 1 else { return images.first }
        let width = images.map(\.width).max() ?? 0
        let height = images.reduce(0) { $0 + $1.height } + gap * (images.count - 1)
        guard width > 0, height > 0,
              let ctx = CGContext(
                  data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        ctx.setFillColor(CGColor(gray: 0.85, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        var y = 0 // from the top
        for image in images {
            ctx.setFillColor(CGColor(gray: 1, alpha: 1))
            let rect = CGRect(x: 0, y: height - y - image.height, width: width, height: image.height)
            ctx.fill(rect)
            ctx.draw(image, in: CGRect(x: 0, y: rect.minY, width: CGFloat(image.width), height: CGFloat(image.height)))
            y += image.height + gap
        }
        return ctx.makeImage()
    }

    private static func compose(_ segments: [PageSegment], width: Int) -> CGImage? {
        let height = segments.reduce(0) { $0 + max(0, $1.bottom - $1.top) }
        guard width > 0, height > 0,
              let ctx = CGContext(
                  data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        var y = 0 // from the top
        for segment in segments {
            let h = segment.bottom - segment.top
            guard h > 0,
                  let crop = segment.image.cropping(to: CGRect(x: 0, y: segment.top, width: segment.image.width, height: h))
            else { continue }
            // CGContext origin is bottom-left.
            ctx.draw(crop, in: CGRect(x: segment.x, y: height - y - h, width: segment.image.width, height: h))
            y += h
        }
        return ctx.makeImage()
    }
}
