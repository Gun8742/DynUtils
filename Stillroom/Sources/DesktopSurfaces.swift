import AppKit

struct DesktopEdge: Equatable {
    let minX: CGFloat
    let maxX: CGFloat
    let y: CGFloat
    var id: Int = 0
    var isDock = false

    var dockRadius: CGFloat = 0

    // macOS does not report a window's corner radius. These were measured on macOS 27, where the
    // corner is a continuous curve, flatter than a circle. Earlier releases use a small circle.
    static let cornerRadius: CGFloat = { if #available(macOS 26, *) { 24 } else { 10 } }()
    private static let cornerExponent: CGFloat = { if #available(macOS 26, *) { 3 } else { 2 } }()

    /// Zero for the floor and for a Dock strip whose real ends are unknown.
    var radius: CGFloat {
        min(isDock ? dockRadius : id >= 0 ? Self.cornerRadius : 0, (maxX - minX) / 2)
    }

    /// How far the rounded corner sits below the flat top edge at `x`.
    func cornerDrop(at x: CGFloat) -> CGFloat {
        let radius = radius
        let inset = min(radius, max(0, radius - min(x - minX, maxX - x)))
        guard inset > 0 else { return 0 }
        let n = Self.cornerExponent
        return radius - pow(pow(radius, n) - pow(inset, n), 1 / n)
    }

    static func firstImpact(from origin: CGPoint, velocity: CGVector, before end: CGFloat,
                            edges: [Self]) -> CGFloat? {
        guard velocity.dy < 0 else { return nil }
        return edges.compactMap { edge -> CGFloat? in
            let time = (edge.y - origin.y) / velocity.dy
            guard time >= 0, time < end else { return nil }
            let x = origin.x + time * velocity.dx
            return (edge.minX...edge.maxX).contains(x) ? time : nil
        }.min()
    }

    static func nearby(x: CGFloat, y: CGFloat, height: CGFloat, edges: [Self]) -> Self? {
        edges.first { edge in
            x >= edge.minX && x <= edge.maxX && y >= edge.y && y - edge.y < height
        }
    }

}

struct DesktopSnowWall {
    let windowID: Int
    let bounds: CGRect
    let foreground: [CGRect]

    func covered(at point: CGPoint) -> Bool {
        foreground.contains { $0.contains(point) }
    }
}

struct DesktopWindowSnapshot {
    struct Surface {
        let id: Int
        let bounds: CGRect
        var isDock = false
        // True when the Dock's length is unknown and the strip covers the whole screen side.
        var spansSide = false
    }

    // The Dock's own window can span the whole display, so use the space macOS reserves for it.
    // `list` is the Dock's icon list from Accessibility and trims the strip to the Dock's length.
    // Without it the strip covers the full screen side. An auto-hidden Dock reserves too little to count.
    static func dockSurface(screen: CGRect, visible: CGRect, id: Int, list: CGRect? = nil) -> Surface? {
        let bottom = visible.minY - screen.minY
        let left = visible.minX - screen.minX
        let right = screen.maxX - visible.maxX
        let bounds: CGRect
        if bottom >= 24 {
            bounds = CGRect(x: screen.minX, y: screen.minY, width: screen.width, height: bottom)
        } else if left >= 24 {
            bounds = CGRect(x: screen.minX, y: visible.minY, width: left, height: visible.height)
        } else if right >= 24 {
            bounds = CGRect(x: visible.maxX, y: visible.minY, width: right, height: visible.height)
        } else {
            return nil
        }
        guard let list, list.intersects(bounds) else {
            return Surface(id: id, bounds: bounds, isDock: true, spansSide: true)
        }
        let trimmed = bottom >= 24
            ? CGRect(x: list.minX, y: bounds.minY, width: list.width, height: bounds.height)
            : CGRect(x: bounds.minX, y: list.minY, width: bounds.width, height: list.height)
        return Surface(id: id, bounds: trimmed.intersection(bounds), isDock: true)
    }

    let edges: [DesktopEdge]
    let foreground: [Int: [CGRect]]
    let snowWalls: [DesktopSnowWall]

    init(frame: CGRect, surfaces: [Surface]) {
        let visible = surfaces.filter { surface in
            guard surface.bounds.intersects(frame) else { return false }
            guard surface.isDock else { return true }
            let bounds = surface.bounds
            let nearSide = bounds.minX <= frame.minX + 28 || bounds.maxX >= frame.maxX - 28
            let nearBottom = bounds.minY <= frame.minY + 28
            return (nearSide && bounds.width <= 160) || (nearBottom && bounds.height <= 160)
        }.prefix(48)
        var edges: [DesktopEdge] = []
        var foreground: [Int: [CGRect]] = [:]
        var snowWalls: [DesktopSnowWall] = []
        var earlier: [CGRect] = []

        // The window list is ordered from front to back. Keep full ledge coordinates for each bank.
        for surface in visible {
            let local = surface.bounds.offsetBy(dx: -frame.minX, dy: -frame.minY)
            let overlapping = earlier.filter { $0.maxX >= local.minX && $0.minX <= local.maxX }
            if snowWalls.count < 24 {
                snowWalls.append(DesktopSnowWall(windowID: surface.id, bounds: local, foreground: overlapping))
            }
            if edges.count < 24, local.maxY > 0, local.maxY < frame.height {
                // The Dock's corners grow with its thickness (about 28 pt on a 74 pt strip).
                let dockRadius = surface.isDock && !surface.spansSide ? min(local.width, local.height) * 0.38 : 0
                edges.append(DesktopEdge(minX: local.minX, maxX: local.maxX, y: local.maxY,
                                         id: surface.id, isDock: surface.isDock, dockRadius: dockRadius))
                foreground[surface.id] = overlapping
            }
            earlier.append(local)
        }
        // A full-side estimate is wider than the Dock itself, so it must not hide floor snow.
        foreground[-1] = visible.filter { !$0.spansSide }.map { $0.bounds.offsetBy(dx: -frame.minX, dy: -frame.minY) }
        self.edges = edges
        self.foreground = foreground
        self.snowWalls = snowWalls
    }

    var coveredLedges: [Int: [ClosedRange<CGFloat>]] {
        var ranges: [Int: [ClosedRange<CGFloat>]] = [:]
        for edge in edges {
            let spans = (foreground[edge.id] ?? []).compactMap { window -> ClosedRange<CGFloat>? in
                guard window.minY <= edge.y, window.maxY >= edge.y else { return nil }
                let left = max(edge.minX, window.minX)
                let right = min(edge.maxX, window.maxX)
                return left <= right ? left...right : nil
            }
            if !spans.isEmpty { ranges[edge.id] = spans }
        }
        return ranges
    }
}

@MainActor
enum DesktopWindowSampler {
    private static var lastCapture = -Double.infinity
    private static var surfaces: [DesktopWindowSnapshot.Surface] = []

    private static var lastDockRead = -Double.infinity
    private static var dockList: CGRect?
    private static var dockActiveUntil = -Double.infinity

    /// True while the Dock may be changing size: the pointer is on it, or it was a moment ago and
    /// is still shrinking back, or its length just changed.
    static func dockActive(at now: TimeInterval) -> Bool {
        if pointerNearDock() { dockActiveUntil = now + 0.8 }
        return now < dockActiveUntil
    }

    static func snapshot(in frame: CGRect, at now: TimeInterval) -> DesktopWindowSnapshot {
        // Multiple display overlays share the same WindowServer read within a tick.
        if now - lastCapture >= 1.0 / 60 - 0.002 {
            lastCapture = now
            // Each read is a call into another process. The Dock changes rarely, except while
            // magnification follows a pointer over it, so read every frame only then.
            if now - lastDockRead >= (dockActive(at: now) ? 1.0 / 60 - 0.002 : 0.2) {
                lastDockRead = now
                let list = readDockList()
                if list != dockList { dockActiveUntil = now + 0.8 }
                dockList = list
            }
            surfaces = capture().map { dockSurfaces() + $0 } ?? surfaces
        }
        return DesktopWindowSnapshot(frame: frame, surfaces: surfaces)
    }

    // Ids below -1 cannot collide with window numbers or the floor.
    private static func dockSurfaces() -> [DesktopWindowSnapshot.Surface] {
        NSScreen.screens.enumerated().compactMap { index, screen in
            DesktopWindowSnapshot.dockSurface(screen: screen.frame, visible: screen.visibleFrame,
                                              id: -2 - index, list: dockList)
        }
    }

    private static func pointerNearDock() -> Bool {
        let mouse = NSEvent.mouseLocation
        return dockSurfaces().contains { $0.bounds.insetBy(dx: -48, dy: -48).contains(mouse) }
    }

    // Returns nil until the user allows Accessibility for this app.
    private static func readDockList() -> CGRect? {
        guard AXIsProcessTrusted(),
              let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first
        else { return nil }
        let app = AXUIElementCreateApplication(dock.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 0.1)
        func value(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
            var result: CFTypeRef?
            return AXUIElementCopyAttributeValue(element, name as CFString, &result) == .success ? result : nil
        }
        guard let children = value(app, kAXChildrenAttribute) as? [AXUIElement],
              let list = children.first(where: { value($0, kAXRoleAttribute) as? String == kAXListRole }),
              let position = value(list, kAXPositionAttribute), let size = value(list, kAXSizeAttribute)
        else { return nil }
        var origin = CGPoint.zero
        var extent = CGSize.zero
        guard AXValueGetValue(position as! AXValue, .cgPoint, &origin),
              AXValueGetValue(size as! AXValue, .cgSize, &extent) else { return nil }
        let mainTop = CGDisplayBounds(CGMainDisplayID()).height
        return CGRect(x: origin.x, y: mainTop - origin.y - extent.height, width: extent.width, height: extent.height)
    }

    private static func capture() -> [DesktopWindowSnapshot.Surface]? {
        guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                       kCGNullWindowID) as? [[String: Any]] else { return nil }
        let mainTop = CGDisplayBounds(CGMainDisplayID()).height
        return windows.compactMap { info in
            guard let layer = info[kCGWindowLayer as String] as? Int,
                  let id = info[kCGWindowNumber as String] as? Int,
                  (info[kCGWindowAlpha as String] as? Double ?? 1) > 0.05,
                  let raw = info[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: raw),
                  rect.width >= 40, rect.height >= 40 else { return nil }
            guard layer == 0 else { return nil }
            let bounds = CGRect(x: rect.minX, y: mainTop - rect.maxY, width: rect.width, height: rect.height)
            return DesktopWindowSnapshot.Surface(id: id, bounds: bounds)
        }
    }
}

enum DesktopProp: String, CaseIterable, Codable, Identifiable {
    case snowman, tree
    var id: String { rawValue }
    var title: String { rawValue.capitalized }
}
