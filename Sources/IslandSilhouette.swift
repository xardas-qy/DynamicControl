import CoreGraphics
import SwiftUI

struct IslandPose: Equatable {
    let width: CGFloat
    // Negative while the opening or closing silhouette is inside the physical notch.
    let height: CGFloat

    static func between(_ start: Self, _ end: Self, progress: CGFloat, opening: Bool) -> Self {
        guard progress < 1 else { return end }
        let widthProgress = opening ? spring(max(0, (progress - 0.08) / 0.92)) : ease(progress)
        let heightProgress = opening ? spring(progress) : ease(max(0, (progress - 0.07) / 0.93))
        return Self(width: start.width + (end.width - start.width) * widthProgress,
                    height: start.height + (end.height - start.height) * heightProgress)
    }

    private static func ease(_ x: CGFloat) -> CGFloat {
        let fraction = min(1, max(0, x))
        return fraction * fraction * (3 - 2 * fraction)
    }

    private static func spring(_ x: CGFloat) -> CGFloat {
        let envelope = exp(-8.5 * x)
        return 1 - envelope * (cos(9 * x) + (8.5 / 9) * sin(9 * x))
    }
}

enum IslandSilhouette {
    static func expandedWidth(contentWidth: CGFloat, notchWidth: CGFloat?) -> CGFloat {
        // Allow five points on each side for the curved join at the screen's top edge.
        guard let notchWidth else { return contentWidth }
        return max(contentWidth, notchWidth + 10)
    }

    static func panelFrame(anchor: CGPoint, canvas: CGSize) -> CGRect {
        CGRect(x: anchor.x - canvas.width / 2, y: anchor.y - canvas.height,
               width: canvas.width, height: canvas.height)
    }

    static func menuBarFrame(anchor: CGPoint, canvas: CGSize, notchDepth: CGFloat) -> CGRect {
        CGRect(x: anchor.x - canvas.width / 2, y: anchor.y,
               width: canvas.width, height: notchDepth)
    }

    static func menuBarPath(_ path: CGPath, canvas: CGSize) -> CGPath {
        var transform = CGAffineTransform(translationX: 0, y: -canvas.height)
        return path.copy(using: &transform) ?? path
    }

    static func outline(pose: IslandPose, in canvas: CGSize, notchDepth: CGFloat) -> CGPath {
        // Canvas coordinates start below the menu bar. Extend the mask up to the bezel so the
        // black area in the menu bar and the panel below form one uninterrupted silhouette.
        let height = max(0.5, notchDepth + pose.height)
        let width = max(0.5, pose.width)
        let top = canvas.height + notchDepth
        let rect = CGRect(x: (canvas.width - width) / 2, y: top - height, width: width, height: height)
        let attached = notchDepth > 0
        let join = attached ? min(5, rect.height / 4, rect.width / 10) : 0
        let body = rect.insetBy(dx: join, dy: 0)
        let radius = min(14, body.width / 3.2, (body.height - join) / (attached ? 1.6 : 3.2))
        // SwiftUI's top corners are at minY, the lower edge in AppKit coordinates.
        let radii = RectangleCornerRadii(topLeading: radius, bottomLeading: attached ? 0 : radius,
                                         bottomTrailing: attached ? 0 : radius, topTrailing: radius)
        let roundedBody = Path(roundedRect: body, cornerRadii: radii, style: .continuous).cgPath
        guard attached else { return roundedBody }

        // The small flared corners now join the bezel, at the very top of the display.
        let curve = join * 0.5523
        let bottomOfJoin = rect.maxY - join
        let path = CGMutablePath()
        path.addPath(roundedBody)
        path.move(to: CGPoint(x: rect.maxX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.addCurve(to: CGPoint(x: body.minX, y: bottomOfJoin),
                      control1: CGPoint(x: rect.minX + curve, y: rect.maxY),
                      control2: CGPoint(x: body.minX, y: bottomOfJoin + curve))
        path.addLine(to: CGPoint(x: body.maxX, y: bottomOfJoin))
        path.addCurve(to: CGPoint(x: rect.maxX, y: rect.maxY),
                      control1: CGPoint(x: body.maxX, y: bottomOfJoin + curve),
                      control2: CGPoint(x: rect.maxX - curve, y: rect.maxY))
        path.closeSubpath()
        return path
    }

    static func visiblePose(path: CGPath, canvas: CGSize) -> IslandPose {
        let rect = path.boundingBoxOfPath
        return IslandPose(width: rect.width, height: canvas.height - rect.minY)
    }
}

struct IslandTopBand {
    let frame: CGRect
    let panelFrame: CGRect
    let path: CGPath
    let frames: [CGPath]
    let duration: TimeInterval
    let opacityFrom: Float
    let opacityTo: Float
}
