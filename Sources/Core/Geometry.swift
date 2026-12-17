import AppKit

let minimumWindowWidth: CGFloat = 160

private func clipped(_ value: CGFloat, _ low: CGFloat, _ high: CGFloat) -> CGFloat {
    min(high, max(low, value))
}

/// All fitting and dragging is done in backing pixels. Round the size *before* locating
/// the opposite edge, so an odd width cannot move its anchor by a whole pixel.
private struct PixelGrid {
    let scale: CGFloat
    let bounds: CGRect

    init(area: CGRect, scale: CGFloat) {
        let s = scale.isFinite && scale > 0 ? scale : 1
        self.scale = s
        let left = ceil(area.minX * s), bottom = ceil(area.minY * s)
        // If even one full pixel cannot fit, retain a nonempty one-pixel window.
        bounds = CGRect(x: left, y: bottom,
                        width: max(1, floor(area.maxX * s) - left),
                        height: max(1, floor(area.maxY * s) - bottom))
    }

    func minimumWidth(aspect: CGFloat) -> CGFloat {
        min(minimumWindowWidth * scale, bounds.width, bounds.height * aspect)
    }

    func frame(width: CGFloat, height: CGFloat, anchor: CGPoint, fraction: CGPoint) -> CGRect {
        let w = clipped(width.rounded(), 1, bounds.width)
        let h = clipped(height.rounded(), 1, bounds.height)
        let x = clipped((anchor.x - fraction.x * w).rounded(), bounds.minX, bounds.maxX - w)
        let y = clipped((anchor.y - fraction.y * h).rounded(), bounds.minY, bounds.maxY - h)
        return CGRect(x: x / scale, y: y / scale, width: w / scale, height: h / scale)
    }
}

func fittedFrame(pixels: CGSize, zoom: CGFloat = 1, area: NSRect, scale: CGFloat, center: NSPoint) -> NSRect {
    let grid = PixelGrid(area: area, scale: scale)
    let sourceWidth = pixels.width.isFinite && pixels.width > 0 ? pixels.width : 1
    let sourceHeight = pixels.height.isFinite && pixels.height > 0 ? pixels.height : 1
    let aspect = sourceWidth / sourceHeight
    let target = sourceWidth * (zoom.isFinite ? max(0, zoom) : 1)
    let width = clipped(target, grid.minimumWidth(aspect: aspect),
                        min(grid.bounds.width, grid.bounds.height * aspect))
    let anchor = CGPoint(x: center.x * grid.scale, y: center.y * grid.scale)
    return grid.frame(width: width, height: width / aspect, anchor: anchor,
                      fraction: CGPoint(x: 0.5, y: 0.5))
}

/// A side or corner of the borderless window. Coordinates use AppKit's upward y-axis.
struct ResizeHandle: Equatable {
    let x: CGFloat
    let y: CGFloat
    static let inset: CGFloat = 4

    static func zones(in bounds: NSRect) -> [(ResizeHandle, NSRect)] {
        let b = inset
        guard bounds.size.width > 2 * b, bounds.size.height > 2 * b else { return [] }
        let xs = [bounds.minX, bounds.minX + b, bounds.maxX - b, bounds.maxX]
        let ys = [bounds.minY, bounds.minY + b, bounds.maxY - b, bounds.maxY]
        var zones: [(ResizeHandle, NSRect)] = []
        for i in 0..<3 {
            for j in 0..<3 where i != 1 || j != 1 {
                let region = NSRect(x: xs[i], y: ys[j], width: xs[i+1] - xs[i], height: ys[j+1] - ys[j])
                zones.append((ResizeHandle(x: CGFloat(i-1), y: CGFloat(j-1)), region))
            }
        }
        return zones
    }

    var cursor: NSCursor {
        if #available(macOS 15, *) {
            let position: NSCursor.FrameResizePosition
            switch (x, y) {
            case (-1, -1): position = .bottomLeft
            case (-1,  1): position = .topLeft
            case ( 1, -1): position = .bottomRight
            case ( 1,  1): position = .topRight
            case (-1,  0): position = .left
            case ( 1,  0): position = .right
            case ( 0, -1): position = .bottom
            default:       position = .top
            }
            return .frameResize(position: position, directions: .all)
        }
        return x == 0 ? .resizeUpDown : .resizeLeftRight
    }

    func resized(_ frame: NSRect, delta: NSPoint, aspect: CGFloat, area: NSRect, scale: CGFloat = 1) -> NSRect {
        let grid = PixelGrid(area: area, scale: scale)
        let s = grid.scale, b = grid.bounds
        let ratio = aspect.isFinite && aspect > 0 ? aspect : 1
        let fraction = CGPoint(x: (1 - x) / 2, y: (1 - y) / 2)
        let original = CGPoint(x: (frame.minX + fraction.x * frame.width) * s,
                               y: (frame.minY + fraction.y * frame.height) * s)
        let minW = grid.minimumWidth(aspect: ratio), minH = minW / ratio
        // Preserve the rounding already performed on a different display at drag start.
        if delta == .zero, frame.width * s >= minW, abs(frame.height - frame.width / ratio) <= 1,
           b.contains(CGRect(x: frame.minX * s, y: frame.minY * s, width: frame.width * s, height: frame.height * s)) {
            return grid.frame(width: frame.width * s, height: frame.height * s, anchor: original, fraction: fraction)
        }

        // A window may have been dragged partly offscreen. Move its anchor only as far
        // as necessary for the smallest legal frame to fit on this display.
        let anchor = CGPoint(
            x: clipped(original.x, b.minX + fraction.x * minW, b.maxX - (1 - fraction.x) * minW),
            y: clipped(original.y, b.minY + fraction.y * minH, b.maxY - (1 - fraction.y) * minH)
        )
        func span(_ anchor: CGFloat, _ direction: CGFloat, _ low: CGFloat, _ high: CGFloat) -> CGFloat {
            if direction < 0 { return anchor - low }
            if direction > 0 { return high - anchor }
            return 2 * min(anchor - low, high - anchor)
        }
        let limitW = span(anchor.x, x, b.minX, b.maxX)
        let limitH = span(anchor.y, y, b.minY, b.maxY)
        // Orthogonally project the pointer displacement onto the allowed resize axis.
        let dy = y / ratio
        let change = (x * delta.x + dy * delta.y) / (x * x + dy * dy)
        let width = clipped((frame.width + change) * s, minW, min(limitW, limitH * ratio))
        return grid.frame(width: width, height: width / ratio, anchor: anchor, fraction: fraction)
    }
}

/// Invert the preview layer's resizeAspect transform, including AppKit's Y inversion.
/// Clamp only an already active drag or release. Black bars are not input targets.
func videoPosition(_ point: CGPoint, in bounds: CGRect, aspect: CGFloat, clampToBounds: Bool = false) -> CGPoint? {
    guard bounds.size.width > 0, bounds.size.height > 0, bounds.isFiniteRect,
          point.x.isFinite, point.y.isFinite, aspect.isFinite, aspect > 0 else { return nil }
    let imageRect: CGRect
    if bounds.width / bounds.height > aspect {
        let width = bounds.height * aspect
        imageRect = CGRect(x: bounds.midX - width / 2, y: bounds.minY, width: width, height: bounds.height)
    } else {
        let height = bounds.width / aspect
        imageRect = CGRect(x: bounds.minX, y: bounds.midY - height / 2, width: bounds.width, height: height)
    }
    guard imageRect.width > 0, imageRect.height > 0 else { return nil }
    if !clampToBounds && (point.x < imageRect.minX || point.x > imageRect.maxX ||
                          point.y < imageRect.minY || point.y > imageRect.maxY) { return nil }
    return CGPoint(x: clipped((point.x - imageRect.minX) / imageRect.width, 0, 1),
                   y: clipped((imageRect.maxY - point.y) / imageRect.height, 0, 1))
}

/// The anchor is normalized from bottom left. Pan is a displacement in view points.
/// Keep the anchor fixed during zoom and limit panning to the expanded layer's edges.
func videoViewport(in bounds: CGRect, magnifiedAt anchor: CGPoint?, scale: CGFloat = 2, pan: CGPoint = .zero) -> CGRect {
    guard let anchor, scale.isFinite, scale > 1, bounds.isFiniteRect,
          bounds.size.width > 0, bounds.size.height > 0 else { return bounds }
    let w = bounds.width * scale, h = bounds.height * scale
    guard w.isFinite, h.isFinite else { return bounds }
    let x = bounds.minX - (w - bounds.width) * clipped(anchor.x, 0, 1) + pan.x
    let y = bounds.minY - (h - bounds.height) * clipped(anchor.y, 0, 1) + pan.y
    return CGRect(x: clipped(x, bounds.maxX - w, bounds.minX),
                  y: clipped(y, bounds.maxY - h, bounds.minY), width: w, height: h)
}

private extension CGRect {
    var isFiniteRect: Bool { minX.isFinite && minY.isFinite && maxX.isFinite && maxY.isFinite }
}
