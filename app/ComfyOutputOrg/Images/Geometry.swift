import CoreGraphics

/// A box in fractions of the upright image, origin at the top left.
struct NormalizedBox: Sendable, Equatable {
    let x, y, width, height: Double

    /// Clamped to the image. `nil` when nothing visible is left.
    var clamped: NormalizedBox? {
        guard [x, y, width, height].allSatisfy(\.isFinite) else { return nil }
        let left = min(max(x, 0), 1), top = min(max(y, 0), 1)
        let right = min(max(x + width, 0), 1), bottom = min(max(y + height, 0), 1)
        guard right > left, bottom > top else { return nil }
        return NormalizedBox(x: left, y: top, width: right - left, height: bottom - top)
    }

    /// Where to draw the box. `frame` is the image's place on screen in a top-left coordinate space, at any zoom.
    func rect(in frame: CGRect) -> CGRect? {
        guard let box = clamped else { return nil }
        return CGRect(x: frame.minX + box.x * frame.width, y: frame.minY + box.y * frame.height,
                      width: box.width * frame.width, height: box.height * frame.height)
    }
}

/// Zoom relative to "fit", and pan as a fraction of the drawn size, so several panes can share one state.
struct ZoomState: Sendable, Equatable {
    static let range: ClosedRange<CGFloat> = 1...24

    var scale: CGFloat = 1
    var pan = CGSize.zero

    var isFit: Bool { scale == 1 }

    static func fitSize(_ image: CGSize, in container: CGSize) -> CGSize {
        guard image.width > 0, image.height > 0, container.width > 0, container.height > 0 else { return .zero }
        let ratio = min(container.width / image.width, container.height / image.height)
        return CGSize(width: image.width * ratio, height: image.height * ratio)
    }

    func frame(image: CGSize, container: CGSize) -> CGRect {
        let fit = Self.fitSize(image, in: container)
        let size = CGSize(width: fit.width * scale, height: fit.height * scale)
        let pan = clampedPan(size: size, container: container)
        return CGRect(x: (container.width - size.width) / 2 + pan.width * size.width,
                      y: (container.height - size.height) / 2 + pan.height * size.height,
                      width: size.width, height: size.height)
    }

    /// Zooms while keeping the point under the pointer still.
    mutating func zoom(by factor: CGFloat, at point: CGPoint, image: CGSize, container: CGSize) {
        let before = frame(image: image, container: container)
        guard before.width > 0, before.height > 0, factor.isFinite, factor > 0 else { return }
        let u = (point.x - before.minX) / before.width, v = (point.y - before.minY) / before.height
        scale = min(max(scale * factor, Self.range.lowerBound), Self.range.upperBound)
        let fit = Self.fitSize(image, in: container)
        let size = CGSize(width: fit.width * scale, height: fit.height * scale)
        pan = CGSize(width: (point.x - u * size.width + size.width / 2 - container.width / 2) / size.width,
                     height: (point.y - v * size.height + size.height / 2 - container.height / 2) / size.height)
        pan = clampedPan(size: size, container: container)
    }

    mutating func pan(by delta: CGSize, image: CGSize, container: CGSize) {
        let size = frame(image: image, container: container).size
        guard size.width > 0, size.height > 0 else { return }
        pan = clampedPan(size: size, container: container)
        pan.width += delta.width / size.width
        pan.height += delta.height / size.height
        pan = clampedPan(size: size, container: container)
    }

    /// Never lets an edge of the image come inside the pane.
    private func clampedPan(size: CGSize, container: CGSize) -> CGSize {
        func clamp(_ value: CGFloat, _ drawn: CGFloat, _ available: CGFloat) -> CGFloat {
            guard drawn > available, drawn > 0 else { return 0 }
            let limit = (drawn - available) / 2 / drawn
            return min(max(value, -limit), limit)
        }
        return CGSize(width: clamp(pan.width, size.width, container.width),
                      height: clamp(pan.height, size.height, container.height))
    }
}
