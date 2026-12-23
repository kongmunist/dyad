import Foundation

/// Normalized metadata for one active display in macOS virtual desktop coordinates.
public struct DisplayDescriptor: Codable, Equatable, Hashable {
    public let id: UInt32
    public let name: String
    public let builtin: Bool
    public let main: Bool
    public let vendorID: UInt32
    public let modelID: UInt32
    public let x: Int
    public let y: Int
    public let width: Int
    public let height: Int
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let scale: Double

    public init(
        id: UInt32,
        name: String,
        builtin: Bool,
        main: Bool,
        vendorID: UInt32 = 0,
        modelID: UInt32 = 0,
        x: Int,
        y: Int,
        width: Int,
        height: Int,
        pixelWidth: Int? = nil,
        pixelHeight: Int? = nil,
        scale: Double = 1.0
    ) {
        self.id = id
        self.name = name
        self.builtin = builtin
        self.main = main
        self.vendorID = vendorID
        self.modelID = modelID
        self.x = x
        self.y = y
        self.width = width
        self.height = height
        self.pixelWidth = pixelWidth ?? Int((Double(width) * scale).rounded())
        self.pixelHeight = pixelHeight ?? Int((Double(height) * scale).rounded())
        self.scale = (scale * 100).rounded() / 100
    }
}

/// Pure, unit-testable helpers for multi-monitor telemetry payloads and window-to-display mapping.
public enum DisplayTopology {
    /// Deterministic ordering (main first, built-in before external, then ascending display ID)
    /// so `EnvironmentObservationFilter` signatures never churn on identical monitor arrangements.
    public static func canonicalOrder(_ displays: [DisplayDescriptor]) -> [DisplayDescriptor] {
        displays.sorted { lhs, rhs in
            if lhs.main != rhs.main { return lhs.main }
            if lhs.builtin != rhs.builtin { return lhs.builtin }
            return lhs.id < rhs.id
        }
    }

    /// Compact telemetry payload for the SQLite metadata stream (`display_topology`).
    public static func telemetryFields(from displays: [DisplayDescriptor]) -> [String: Any] {
        let ordered = canonicalOrder(displays)
        let externalCount = ordered.filter { !$0.builtin }.count
        let items: [[String: Any]] = ordered.map { d in
            [
                "id": d.id,
                "name": d.name,
                "builtin": d.builtin,
                "main": d.main,
                "vendor_id": d.vendorID,
                "model_id": d.modelID,
                "x": d.x,
                "y": d.y,
                "width": d.width,
                "height": d.height,
                "pixel_width": d.pixelWidth,
                "pixel_height": d.pixelHeight,
                "scale": d.scale,
            ]
        }
        return [
            "count": ordered.count,
            "external_count": externalCount,
            "has_external": externalCount > 0,
            "displays": items,
        ]
    }

    /// Backwards-compatible payload for `runtime/display-layout.json` consumed by TimelineViewer.
    public static func layoutFileFields(from displays: [DisplayDescriptor], capturedAtMS: Int64) -> [String: Any] {
        let ordered = canonicalOrder(displays)
        let items: [[String: Any]] = ordered.map { d in
            [
                "id": d.id,
                "name": d.name,
                "builtin": d.builtin,
                "main": d.main,
                "vendor_id": d.vendorID,
                "model_id": d.modelID,
                "x": d.x,
                "y": d.y,
                "width": d.width,
                "height": d.height,
                "scale": d.scale,
            ]
        }
        return [
            "captured_at": capturedAtMS,
            "count": ordered.count,
            "external_count": ordered.filter { !$0.builtin }.count,
            "displays": items,
        ]
    }

    /// Resolves which display owns a window frame in global CoreGraphics coordinates
    /// (origin at top-left of main display, matching AX `kAXPositionAttribute` + `CGDisplayBounds`).
    /// Picks the display with maximum intersection area; falls back to nearest display center.
    public static func displayForWindow(
        x: Double,
        y: Double,
        width: Double,
        height: Double,
        displays: [DisplayDescriptor]
    ) -> DisplayDescriptor? {
        guard !displays.isEmpty else { return nil }
        let ordered = canonicalOrder(displays)
        let wx1 = x
        let wy1 = y
        let wx2 = x + max(0, width)
        let wy2 = y + max(0, height)

        var bestOverlap: DisplayDescriptor?
        var bestArea: Double = 0
        for d in ordered {
            let dx1 = Double(d.x)
            let dy1 = Double(d.y)
            let dx2 = dx1 + Double(max(0, d.width))
            let dy2 = dy1 + Double(max(0, d.height))
            let ox = max(0, min(wx2, dx2) - max(wx1, dx1))
            let oy = max(0, min(wy2, dy2) - max(wy1, dy1))
            let area = ox * oy
            if area > bestArea {
                bestArea = area
                bestOverlap = d
            }
        }
        if let bestOverlap { return bestOverlap }

        // Fallback: nearest display center (handles zero-size or partially offscreen windows)
        let wcx = x + max(0, width) * 0.5
        let wcy = y + max(0, height) * 0.5
        return ordered.min { lhs, rhs in
            let ldx = (Double(lhs.x) + Double(lhs.width) * 0.5) - wcx
            let ldy = (Double(lhs.y) + Double(lhs.height) * 0.5) - wcy
            let rdx = (Double(rhs.x) + Double(rhs.width) * 0.5) - wcx
            let rdy = (Double(rhs.y) + Double(rhs.height) * 0.5) - wcy
            return (ldx * ldx + ldy * ldy) < (rdx * rdx + rdy * rdy)
        }
    }
}
