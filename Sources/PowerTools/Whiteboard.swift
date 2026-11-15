import Cocoa
import CoreImage

/// Annotation whiteboard (hold hotkey + E): a full-screen dimmed overlay showing
/// the clipboard image (typically the hold + S shot just taken), centered at its
/// physical size. Draw pen / arrow / rect / text / circle / polygon / line over it,
/// or blur a rect / polygon region (redaction); ⏎ composites the ink at
/// the image's FULL original pixel resolution and copies the result to the
/// clipboard; Esc cancels. Same KeyableWindow + local-monitor recipe as the grid
/// and Quick Capture, because the text tool puts a field editor in play.
@MainActor
final class Whiteboard {
    private var window: NSWindow?
    private var keyMonitor: Any?

    var isVisible: Bool { window != nil }
    /// Mirrored into HotkeyMonitor.whiteboardVisible so the tap swallows plain
    /// Esc and routes it here even when the field editor (or another display's
    /// app) is first responder.
    var onVisibility: ((Bool) -> Void)?

    /// `onSave` gets the annotated PNG at the source image's pixel dimensions.
    /// One of onSave / onCancel is always called so the caller can refocus.
    func present(png: Data, dark: Bool, screen: NSScreen,
                 onSave: @escaping (Data) -> Void, onCancel: @escaping () -> Void) {
        dismiss()
        guard let view = WhiteboardView(png: png, dark: dark) else { onCancel(); return }
        let sf = screen.frame
        let win = KeyableWindow(contentRect: sf, styleMask: .borderless, backing: .buffered, defer: false)
        win.isOpaque = false
        win.backgroundColor = .clear
        win.level = .statusBar
        win.hasShadow = false
        win.ignoresMouseEvents = false
        win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        view.frame = NSRect(origin: .zero, size: sf.size)
        view.onSave = { [weak self] data in self?.dismiss(); onSave(data) }
        view.onCancel = { [weak self] in self?.dismiss(); onCancel() }
        win.contentView = view
        window = win
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        win.makeFirstResponder(view)
        onVisibility?(true)

        // Esc typed into the text tool's field editor doesn't bubble to the view,
        // and the tap can silently die — this monitor is the fallback layer.
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self, weak view] event in
            guard let self, self.window != nil, let view else { return event }
            if event.keyCode == 53 { self.handleEscape(); return nil }  // esc
            if view.isEditingText { return event }  // field editor owns typing (incl. its own ⌘Z)
            if event.modifierFlags.contains(.command) {
                switch event.charactersIgnoringModifiers {
                case "z": view.undo(); return nil
                case "s": view.save(); return nil
                default: return event
                }
            }
            if event.keyCode == 36 || event.keyCode == 76 {  // ⏎ / keypad enter
                if view.isDrawingPolygon { view.finishPolygon() } else { view.save() }
                return nil
            }
            if let n = Int(event.charactersIgnoringModifiers ?? ""), (1...WBTool.allCases.count).contains(n) {
                view.selectTool(WBTool(rawValue: n - 1)!)
                return nil
            }
            return event
        }
    }

    /// Every Esc path (tap dispatch, local monitor, field editor) funnels here:
    /// a live text entry or half-drawn polygon is cancelled first; the next Esc
    /// closes the board.
    func handleEscape() {
        guard let view = window?.contentView as? WhiteboardView else { return }
        if view.isEditingText { view.cancelActiveText() }
        else if view.isDrawingPolygon { view.cancelPolygon() }
        else { view.onCancel?() }
    }

    func dismiss() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        guard window != nil else { return }
        window?.orderOut(nil)
        window = nil
        onVisibility?(false)
    }
}

/// Raw value + 1 is the digit shortcut, so new tools append (keeps 1–7 stable).
enum WBTool: Int, CaseIterable {
    case pen = 0, arrow, rect, text, circle, polygon, line, blurRect, blurPolygon
    var label: String {
        ["Pen 1", "Arrow 2", "Rect 3", "Text 4", "Circle 5", "Polygon 6", "Line 7",
         "Blur Rect 8", "Blur Poly 9"][rawValue]
    }
    /// Click-per-vertex tools share the polygon state machine.
    var isPolygonal: Bool { self == .polygon || self == .blurPolygon }
    /// Blur regions reveal a blurred copy of the image; they ignore color/width.
    var isBlur: Bool { self == .blurRect || self == .blurPolygon }
}

/// One annotation, in IMAGE-LOCAL VIEW POINTS: relative to imageRect.origin,
/// unflipped. Export replays these under a scale CTM (pixels ÷ imageRect width),
/// so ink stays vector-crisp at the image's native resolution.
struct WBStroke {
    var tool: WBTool
    var color: NSColor
    var width: CGFloat = 3          // line width in image-local view points
    var points: [NSPoint]           // pen: full path; arrow/rect/circle/line/blurRect: [start, end]; polygon/blurPolygon: vertices; text: [origin]
    var text: String = ""           // text tool only
    var fontSize: CGFloat = 18      // text tool only, image-local view points
}

final class WhiteboardView: NSView, NSTextFieldDelegate {
    var onSave: ((Data) -> Void)?
    var onCancel: (() -> Void)?

    private let pngOriginal: Data
    private let image: NSImage             // on-screen draw
    private let srcRep: NSBitmapImageRep   // pixel truth for geometry + export
    private let blurred: NSImage?          // whole image pre-blurred once; blur tools clip it to their shape
    private let dark: Bool
    private var strokes: [WBStroke] = []
    private var current: WBStroke?         // in-progress drag
    private var polygon: WBStroke?         // in-progress polygon: vertices placed so far
    private var polygonCursor: NSPoint?    // image-local; rubber-band edge to the next vertex
    private static let closeRadius: CGFloat = 8  // click this close to vertex 1 to close
    private var tool: WBTool = .pen
    private var colorIndex = 0
    private var activeText: NSTextField?

    static let palette: [NSColor] = [
        NSColor(srgbRed: 1.0, green: 0.23, blue: 0.19, alpha: 1),   // red (default)
        NSColor(srgbRed: 1.0, green: 0.8, blue: 0.0, alpha: 1),     // yellow
        NSColor(srgbRed: 0.2, green: 0.78, blue: 0.35, alpha: 1),   // green
        NSColor(srgbRed: 0.4, green: 0.45, blue: 1, alpha: 1),      // app accent blue
        .white,
    ]
    private static let accent = NSColor(srgbRed: 0.4, green: 0.45, blue: 1, alpha: 1)

    // Geometry, recomputed lazily whenever bounds change.
    private(set) var imageRect: NSRect = .zero
    private enum ToolbarItem { case tool(WBTool), color(Int), undo, save, cancel }
    private var toolbarItems: [(item: ToolbarItem, rect: NSRect)] = []
    private var toolbarFrame: NSRect = .zero
    private var geometryBounds: NSRect = .null

    init?(png: Data, dark: Bool) {
        guard let rep = NSBitmapImageRep(data: png), rep.pixelsWide > 0, rep.pixelsHigh > 0,
              let img = NSImage(data: png) else { return nil }
        self.pngOriginal = png
        self.srcRep = rep
        self.image = img
        self.blurred = Self.makeBlurred(rep: rep, size: img.size)
        self.dark = dark
        super.init(frame: .zero)
    }

    /// Gaussian blur of the whole source, at source pixels. Sigma scales with
    /// the image so text is unreadable on both a small crop and a full Retina
    /// display. clampedToExtent keeps the edges from fading to transparent.
    private static func makeBlurred(rep: NSBitmapImageRep, size: NSSize) -> NSImage? {
        guard let ci = CIImage(bitmapImageRep: rep) else { return nil }
        let sigma = max(10, Double(max(rep.pixelsWide, rep.pixelsHigh)) / 110)
        let out = ci.clampedToExtent()
            .applyingGaussianBlur(sigma: sigma)
            .cropped(to: ci.extent)
        guard let cg = CIContext().createCGImage(out, from: ci.extent) else { return nil }
        return NSImage(cgImage: cg, size: size)
    }
    required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { true }
    override var isFlipped: Bool { false }  // y up — matches strokes, bitmap contexts, NSString.draw

    var isEditingText: Bool { activeText != nil }
    var isDrawingPolygon: Bool { polygon != nil }
    /// Committed annotation count — the `whiteboard-live-test` harness asserts on it.
    var strokeCount: Int { strokes.count }
    /// The live text entry, for the harness to type into.
    var activeTextField: NSTextField? { activeText }

    /// For the offscreen `whiteboard-preview` / `whiteboard-export-test` checks.
    func previewSeed(strokes: [WBStroke], tool: WBTool, colorIndex: Int,
                     pendingPolygon: [NSPoint] = [], cursor: NSPoint? = nil) {
        self.strokes = strokes
        self.tool = tool
        self.colorIndex = colorIndex
        polygon = pendingPolygon.isEmpty ? nil
            : WBStroke(tool: tool.isPolygonal ? tool : .polygon,
                       color: Self.palette[colorIndex], points: pendingPolygon)
        polygonCursor = cursor
        needsDisplay = true
    }

    // MARK: - Geometry

    private func recalcIfNeeded() {
        guard geometryBounds != bounds, bounds.width > 0 else { return }
        geometryBounds = bounds

        // Image display size: pixels are truth (PNG DPI metadata lies); show at
        // physical size on this screen, shrink-to-fit, never enlarge.
        let pw = CGFloat(srcRep.pixelsWide), ph = CGFloat(srcRep.pixelsHigh)
        let scale = window?.screen?.backingScaleFactor ?? 2
        let baseW = pw / scale, baseH = ph / scale
        let toolbarBand: CGFloat = 76
        let avail = NSRect(x: bounds.minX + 40, y: bounds.minY + toolbarBand,
                           width: bounds.width - 80, height: bounds.height - toolbarBand - 40)
        let fit = min(1, avail.width / baseW, avail.height / baseH)
        let w = max(1, baseW * fit), h = max(1, baseH * fit)
        imageRect = NSRect(x: (bounds.width - w) / 2,
                           y: avail.minY + (avail.height - h) / 2, width: w, height: h)

        // Toolbar: measured chips + color dots in one centered backdrop bar.
        let chipFont = NSFont.systemFont(ofSize: 12, weight: .semibold)
        let chipH: CGFloat = 30
        let dotSize: CGFloat = 18
        let gap: CGFloat = 8
        let sectionGap: CGFloat = 20

        enum Piece { case chip(ToolbarItem, String), dot(Int), gap(CGFloat) }
        var pieces: [Piece] = WBTool.allCases.map { .chip(.tool($0), $0.label) }
        pieces.append(.gap(sectionGap))
        pieces += (0..<Self.palette.count).map { .dot($0) }
        pieces.append(.gap(sectionGap))
        pieces.append(.chip(.undo, "Undo ⌘Z"))
        pieces.append(.gap(sectionGap))
        pieces.append(.chip(.save, "Save ⏎"))
        pieces.append(.chip(.cancel, "Cancel esc"))

        func pieceWidth(_ p: Piece) -> CGFloat {
            switch p {
            case .chip(_, let label):
                return ceil((label as NSString).size(withAttributes: [.font: chipFont]).width) + 24
            case .dot: return dotSize
            case .gap(let g): return g
            }
        }
        let contentW = pieces.reduce(0) { $0 + pieceWidth($1) } + gap * CGFloat(pieces.count - 1)
        let barH: CGFloat = 46
        toolbarFrame = NSRect(x: (bounds.width - contentW) / 2 - 14, y: 16,
                              width: contentW + 28, height: barH)
        let midY = toolbarFrame.midY
        var x = toolbarFrame.minX + 14
        toolbarItems = []
        for p in pieces {
            let w = pieceWidth(p)
            switch p {
            case .chip(let item, _):
                toolbarItems.append((item, NSRect(x: x, y: midY - chipH / 2, width: w, height: chipH)))
            case .dot(let i):
                toolbarItems.append((.color(i), NSRect(x: x, y: midY - dotSize / 2, width: dotSize, height: dotSize)))
            case .gap: break
            }
            x += w + gap
        }
    }

    private func toImageLocal(_ p: NSPoint) -> NSPoint {
        NSPoint(x: p.x - imageRect.minX, y: p.y - imageRect.minY)
    }

    private func clampedImageLocal(_ p: NSPoint) -> NSPoint {
        let ip = toImageLocal(p)
        return NSPoint(x: min(max(ip.x, 0), imageRect.width),
                       y: min(max(ip.y, 0), imageRect.height))
    }

    // MARK: - Events

    override func mouseDown(with event: NSEvent) {
        recalcIfNeeded()
        let p = convert(event.locationInWindow, from: nil)
        if let hit = toolbarItems.first(where: { $0.rect.insetBy(dx: -4, dy: -4).contains(p) }) {
            commitActiveText()
            switch hit.item {
            case .tool(let t): selectTool(t)  // finishes a pending polygon
            case .color(let i):
                colorIndex = i
                polygon?.color = Self.palette[i]  // recolor the shape being drawn
            case .undo: undo()
            case .save: save()
            case .cancel: onCancel?()
            }
            needsDisplay = true
            return
        }
        // Clicks on the dim area are no-ops (not click-to-cancel — too easy to lose ink).
        guard imageRect.contains(p) else { commitActiveText(); return }
        commitActiveText()
        let ip = toImageLocal(p)
        if tool == .text { beginText(at: ip); return }
        if tool.isPolygonal { placeVertex(at: ip, clickCount: event.clickCount); return }
        current = WBStroke(tool: tool, color: Self.palette[colorIndex],
                           points: tool == .pen ? [ip] : [ip, ip])
    }

    override func mouseDragged(with event: NSEvent) {
        if polygon != nil { trackPolygonCursor(event); return }
        guard current != nil else { return }
        let ip = clampedImageLocal(convert(event.locationInWindow, from: nil))
        if current!.tool == .pen { current!.points.append(ip) } else { current!.points[1] = ip }
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        guard let s = current else { return }
        current = nil
        // Drop degenerates: a bare click with pen, or a <3pt arrow/rect/circle/line/blur rect.
        switch s.tool {
        case .pen:
            if s.points.count >= 2 { strokes.append(s) }
        case .arrow, .rect, .circle, .line, .blurRect:
            if hypot(s.points[1].x - s.points[0].x, s.points[1].y - s.points[0].y) >= 3 { strokes.append(s) }
        case .text, .polygon, .blurPolygon:
            break
        }
        needsDisplay = true
    }

    override func mouseMoved(with event: NSEvent) {
        if polygon != nil { trackPolygonCursor(event) }
    }

    /// Mouse-moved events drive the polygon's rubber-band edge. activeAlways:
    /// the board may not be the key window (activation can lose to the app below).
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {  // Esc — normally handled upstream; belt and braces
            if polygon != nil { cancelPolygon() } else { onCancel?() }
        }
    }

    // MARK: - Actions

    func selectTool(_ t: WBTool) {
        commitActiveText()
        finishPolygon()
        tool = t
        needsDisplay = true
    }

    /// Mid-polygon, undo takes back the last vertex; otherwise the last stroke.
    func undo() {
        commitActiveText()
        if var poly = polygon {
            poly.points.removeLast()
            polygon = poly.points.isEmpty ? nil : poly
        } else {
            _ = strokes.popLast()
        }
        needsDisplay = true
    }

    func save() {
        commitActiveText()
        finishPolygon()
        onSave?(renderAnnotatedPNG() ?? pngOriginal)
    }

    // MARK: - Polygon tool

    /// Each click places a vertex. Clicking back on vertex 1 or double-clicking
    /// closes the shape (⏎ too, via the key monitor).
    private func placeVertex(at ip: NSPoint, clickCount: Int) {
        guard var poly = polygon else {
            // The 2nd click of a double-click that just closed a shape — not a new start.
            guard clickCount == 1 else { return }
            polygon = WBStroke(tool: tool, color: Self.palette[colorIndex], points: [ip])
            polygonCursor = ip
            needsDisplay = true
            return
        }
        // The double-click's first click already placed this vertex.
        if clickCount >= 2 { finishPolygon(); return }
        if poly.points.count >= 3,
           hypot(ip.x - poly.points[0].x, ip.y - poly.points[0].y) <= Self.closeRadius {
            finishPolygon()
            return
        }
        poly.points.append(ip)
        polygon = poly
        needsDisplay = true
    }

    private func trackPolygonCursor(_ event: NSEvent) {
        recalcIfNeeded()
        polygonCursor = clampedImageLocal(convert(event.locationInWindow, from: nil))
        needsDisplay = true
    }

    /// Closes and commits the in-progress polygon; fewer than 3 vertices (or a
    /// shape under 3pt across) isn't a polygon and is dropped.
    func finishPolygon() {
        guard let poly = polygon else { return }
        polygon = nil
        polygonCursor = nil
        let xs = poly.points.map(\.x), ys = poly.points.map(\.y)
        if poly.points.count >= 3,
           max(xs.max()! - xs.min()!, ys.max()! - ys.min()!) >= 3 {
            strokes.append(poly)
        }
        needsDisplay = true
    }

    func cancelPolygon() {
        polygon = nil
        polygonCursor = nil
        needsDisplay = true
    }

    // MARK: - Text tool

    private func beginText(at imgLocal: NSPoint) {
        let origin = NSPoint(x: imgLocal.x + imageRect.minX, y: imgLocal.y + imageRect.minY)
        let width = max(80, imageRect.maxX - origin.x)
        let field = NSTextField(frame: NSRect(x: origin.x, y: origin.y, width: width, height: 26))
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 18, weight: .semibold)
        field.textColor = Self.palette[colorIndex]
        field.usesSingleLineMode = true
        field.lineBreakMode = .byTruncatingTail
        field.placeholderString = "text…"
        field.delegate = self
        field.target = self
        field.action = #selector(commitFromReturn)  // NSTextField fires its action on Return
        addSubview(field)
        activeText = field
        window?.makeFirstResponder(field)
    }

    @objc private func commitFromReturn() { commitActiveText() }

    func commitActiveText() {
        guard let field = activeText else { return }
        let value = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let origin = toImageLocal(field.frame.origin)
        field.removeFromSuperview()
        activeText = nil
        if !value.isEmpty {
            strokes.append(WBStroke(tool: .text, color: field.textColor ?? Self.palette[colorIndex],
                                    points: [origin], text: value))
        }
        window?.makeFirstResponder(self)
        needsDisplay = true
    }

    func cancelActiveText() {
        activeText?.removeFromSuperview()
        activeText = nil
        window?.makeFirstResponder(self)
        needsDisplay = true
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(NSResponder.insertNewline(_:)) { commitActiveText(); return true }
        if selector == #selector(NSResponder.cancelOperation(_:)) { cancelActiveText(); return true }  // esc
        return false
    }

    // MARK: - Drawing

    override func draw(_ dirtyRect: NSRect) {
        recalcIfNeeded()

        // Dim the whole screen so the frozen image reads as "editing", not live UI.
        NSColor.black.withAlphaComponent(dark ? 0.5 : 0.35).setFill()
        bounds.fill()

        image.draw(in: imageRect, from: .zero, operation: .sourceOver, fraction: 1)
        NSColor.white.withAlphaComponent(0.25).setStroke()
        let frame = NSBezierPath(rect: imageRect.insetBy(dx: -0.5, dy: -0.5))
        frame.lineWidth = 1
        frame.stroke()

        // Ink, replayed via the same routine the export uses, clipped to the image.
        NSGraphicsContext.current?.saveGraphicsState()
        NSBezierPath(rect: imageRect).setClip()
        let t = NSAffineTransform()
        t.translateX(by: imageRect.minX, yBy: imageRect.minY)
        t.concat()
        drawInk(live: true)
        if let current, current.tool.isBlur { Self.drawBlurOutline(Self.blurPath(current)) }
        if let polygon { drawPendingPolygon(polygon) }
        NSGraphicsContext.current?.restoreGraphicsState()

        drawToolbar()
    }

    /// Replays every annotation in image-local points under whatever CTM is
    /// current — screen (translate) and export (scale) share it. Blur regions
    /// go FIRST so they only ever redact the screenshot: arrows, boxes and text
    /// drawn over a blurred area stay sharp. `live` adds the in-progress drag
    /// and the half-drawn blur polygon's fill (screen only).
    private func drawInk(live: Bool) {
        let canvas = imageRect.size
        for s in strokes where s.tool.isBlur { drawBlur(Self.blurPath(s), canvas: canvas) }
        if live, let current, current.tool.isBlur { drawBlur(Self.blurPath(current), canvas: canvas) }
        if live, let polygon, polygon.tool == .blurPolygon {
            var pts = polygon.points
            if let polygonCursor { pts.append(polygonCursor) }
            if pts.count >= 3 { drawBlur(Self.blurPath(WBStroke(tool: .blurPolygon, color: .clear, points: pts)), canvas: canvas) }
        }
        for s in strokes where !s.tool.isBlur { Self.drawStroke(s) }
        if live, let current, !current.tool.isBlur { Self.drawStroke(current) }
    }

    /// The blurred copy of the whole image, laid over the canvas and clipped
    /// to the region — so the region shows exactly what's beneath it, blurred.
    private func drawBlur(_ path: NSBezierPath, canvas: NSSize) {
        guard let blurred else { return }
        NSGraphicsContext.current?.saveGraphicsState()
        path.addClip()
        blurred.draw(in: NSRect(origin: .zero, size: canvas), from: .zero, operation: .sourceOver, fraction: 1)
        NSGraphicsContext.current?.restoreGraphicsState()
    }

    private static func blurPath(_ s: WBStroke) -> NSBezierPath {
        let path = NSBezierPath()
        if s.tool == .blurRect, s.points.count >= 2 {
            path.appendRect(NSRect(x: min(s.points[0].x, s.points[1].x), y: min(s.points[0].y, s.points[1].y),
                                   width: abs(s.points[1].x - s.points[0].x), height: abs(s.points[1].y - s.points[0].y)))
        } else if s.points.count >= 3 {
            path.move(to: s.points[0])
            for p in s.points.dropFirst() { path.line(to: p) }
            path.close()
        }
        return path
    }

    /// Dashed white-on-black edge for a blur region still being drawn, so it
    /// reads even over flat areas where the blur itself is invisible.
    private static func drawBlurOutline(_ path: NSBezierPath) {
        path.lineWidth = 1.5
        path.lineJoinStyle = .round
        NSColor.black.withAlphaComponent(0.6).setStroke()
        path.setLineDash(nil, count: 0, phase: 0)
        path.stroke()
        NSColor.white.setStroke()
        path.setLineDash([5, 4], count: 2, phase: 0)
        path.stroke()
    }

    /// The open polyline so far, a rubber-band edge to the cursor, and a ring
    /// on vertex 1 marking where to click to close. Screen-only — never exported.
    private func drawPendingPolygon(_ poly: WBStroke) {
        guard let first = poly.points.first else { return }
        let path = NSBezierPath()
        path.move(to: first)
        for p in poly.points.dropFirst() { path.line(to: p) }
        if let polygonCursor { path.line(to: polygonCursor) }
        if poly.tool == .blurPolygon {
            Self.drawBlurOutline(path)
            NSColor.white.set()
        } else {
            poly.color.set()
            path.lineWidth = poly.width
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            path.stroke()
        }
        let r = Self.closeRadius
        let ring = NSBezierPath(ovalIn: NSRect(x: first.x - r, y: first.y - r, width: r * 2, height: r * 2))
        ring.lineWidth = 1.5
        ring.stroke()
    }

    private func drawToolbar() {
        NSColor.black.withAlphaComponent(0.55).setFill()
        NSBezierPath(roundedRect: toolbarFrame, xRadius: 14, yRadius: 14).fill()

        if polygon != nil {
            let hint = "Click the first point, double-click, or ⏎ to close · ⌘Z removes a point · esc discards"
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 11, weight: .medium),
                .foregroundColor: NSColor.white.withAlphaComponent(0.9),
            ]
            let size = (hint as NSString).size(withAttributes: attrs)
            let pill = NSRect(x: bounds.midX - size.width / 2 - 10, y: toolbarFrame.maxY + 6,
                              width: size.width + 20, height: size.height + 8)
            NSBezierPath(roundedRect: pill, xRadius: pill.height / 2, yRadius: pill.height / 2).fill()
            (hint as NSString).draw(at: NSPoint(x: pill.minX + 10, y: pill.minY + 4), withAttributes: attrs)
        }

        let chipFont = NSFont.systemFont(ofSize: 12, weight: .semibold)
        for (item, rect) in toolbarItems {
            switch item {
            case .color(let i):
                Self.palette[i].setFill()
                let dot = NSBezierPath(ovalIn: rect)
                dot.fill()
                if i == colorIndex {
                    NSColor.white.setStroke()
                    let ring = NSBezierPath(ovalIn: rect.insetBy(dx: -2.5, dy: -2.5))
                    ring.lineWidth = 2
                    ring.stroke()
                }
            case .tool(let t):
                drawChip(t.label, rect: rect, font: chipFont, selected: t == tool, filled: false)
            case .undo:
                drawChip("Undo ⌘Z", rect: rect, font: chipFont, selected: false, filled: false)
            case .save:
                drawChip("Save ⏎", rect: rect, font: chipFont, selected: false, filled: true)
            case .cancel:
                drawChip("Cancel esc", rect: rect, font: chipFont, selected: false, filled: false)
            }
        }
    }

    private func drawChip(_ label: String, rect: NSRect, font: NSFont, selected: Bool, filled: Bool) {
        let path = NSBezierPath(roundedRect: rect, xRadius: 8, yRadius: 8)
        if filled {
            Self.accent.setFill()
            path.fill()
        } else if selected {
            Self.accent.withAlphaComponent(0.35).setFill()
            path.fill()
            Self.accent.setStroke()
            path.lineWidth = 1.5
            path.stroke()
        } else {
            NSColor.white.withAlphaComponent(0.1).setFill()
            path.fill()
        }
        let color: NSColor = (filled || selected) ? .white : NSColor.white.withAlphaComponent(0.85)
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        let size = (label as NSString).size(withAttributes: attrs)
        (label as NSString).draw(at: NSPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2),
                                 withAttributes: attrs)
    }

    /// Shared by on-screen draw (translate CTM) and export (scale CTM) — the
    /// only reason screen and file stay in agreement. Coordinates are
    /// image-local view points.
    private static func drawStroke(_ s: WBStroke) {
        s.color.set()
        switch s.tool {
        case .pen:
            guard s.points.count >= 2 else { return }
            let path = NSBezierPath()
            path.lineWidth = s.width
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            path.move(to: s.points[0])
            for p in s.points.dropFirst() { path.line(to: p) }
            path.stroke()
        case .rect:
            guard s.points.count >= 2 else { return }
            let r = NSRect(x: min(s.points[0].x, s.points[1].x), y: min(s.points[0].y, s.points[1].y),
                           width: abs(s.points[1].x - s.points[0].x), height: abs(s.points[1].y - s.points[0].y))
            let path = NSBezierPath(roundedRect: r, xRadius: 2, yRadius: 2)
            path.lineWidth = s.width
            path.lineJoinStyle = .round
            path.stroke()
        case .line:
            guard s.points.count >= 2 else { return }
            let path = NSBezierPath()
            path.lineWidth = s.width
            path.lineCapStyle = .round
            path.move(to: s.points[0])
            path.line(to: s.points[1])
            path.stroke()
        case .circle:
            guard s.points.count >= 2 else { return }
            let r = NSRect(x: min(s.points[0].x, s.points[1].x), y: min(s.points[0].y, s.points[1].y),
                           width: abs(s.points[1].x - s.points[0].x), height: abs(s.points[1].y - s.points[0].y))
            let path = NSBezierPath(ovalIn: r)
            path.lineWidth = s.width
            path.stroke()
        case .polygon:
            guard s.points.count >= 3 else { return }
            let path = NSBezierPath()
            path.lineWidth = s.width
            path.lineJoinStyle = .round
            path.move(to: s.points[0])
            for p in s.points.dropFirst() { path.line(to: p) }
            path.close()
            path.stroke()
        case .arrow:
            guard s.points.count >= 2 else { return }
            let a = s.points[0], b = s.points[1]
            let angle = atan2(b.y - a.y, b.x - a.x)
            let head = max(10, s.width * 3.5)
            let wing: CGFloat = .pi / 7
            // Shaft stops inside the head so the round cap doesn't poke past the tip.
            let shaftEnd = NSPoint(x: b.x - cos(angle) * head * 0.6, y: b.y - sin(angle) * head * 0.6)
            let shaft = NSBezierPath()
            shaft.lineWidth = s.width
            shaft.lineCapStyle = .round
            shaft.move(to: a)
            shaft.line(to: shaftEnd)
            shaft.stroke()
            let tip = NSBezierPath()
            tip.move(to: b)
            tip.line(to: NSPoint(x: b.x - cos(angle - wing) * head, y: b.y - sin(angle - wing) * head))
            tip.line(to: NSPoint(x: b.x - cos(angle + wing) * head, y: b.y - sin(angle + wing) * head))
            tip.close()
            tip.fill()
        case .text:
            guard let origin = s.points.first, !s.text.isEmpty else { return }
            (s.text as NSString).draw(at: origin, withAttributes: [
                .font: NSFont.systemFont(ofSize: s.fontSize, weight: .semibold),
                .foregroundColor: s.color,
            ])
        case .blurRect, .blurPolygon:
            break  // drawn by drawBlur (needs the blurred image), ahead of all ink
        }
    }

    // MARK: - Export

    /// Composite base + ink at the source's full pixel dimensions. Deterministic
    /// bitmap context (not lockFocus, whose scale is device-dependent): with
    /// rep.size == pixel dims, 1 point == 1 pixel, and one uniform scale CTM maps
    /// image-local view points onto pixels — ink is vector, so it stays crisp.
    ///
    /// (Preview helpers for the `whiteboard-preview` / `whiteboard-export-test`
    /// subcommands live in the extension below.)
    func renderAnnotatedPNG() -> Data? {
        recalcIfNeeded()
        guard imageRect.width > 0 else { return nil }
        let pw = srcRep.pixelsWide, ph = srcRep.pixelsHigh
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pw, pixelsHigh: ph,
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .calibratedRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        rep.size = NSSize(width: pw, height: ph)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ctx
        image.draw(in: NSRect(x: 0, y: 0, width: pw, height: ph),
                   from: .zero, operation: .copy, fraction: 1)
        let t = NSAffineTransform()
        t.scale(by: CGFloat(pw) / imageRect.width)
        t.concat()
        drawInk(live: false)
        ctx.flushGraphics()
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:])
    }
}

// MARK: - Offscreen preview support (whiteboard-preview / whiteboard-export-test)

extension WhiteboardView {
    /// Realizes geometry (normally done on first draw) and returns the
    /// image-local canvas size, so previews can place strokes proportionally.
    func previewCanvasSize() -> NSSize {
        recalcIfNeeded()
        return imageRect.size
    }

    /// One sample stroke per tool, spread across a canvas of the given size.
    static func sampleStrokes(in size: NSSize) -> [WBStroke] {
        let w = size.width, h = size.height
        var squiggle: [NSPoint] = []
        for i in 0...24 {
            squiggle.append(NSPoint(x: w * 0.08 + w * 0.3 * CGFloat(i) / 24,
                                    y: h * 0.22 + sin(CGFloat(i) / 3) * h * 0.06))
        }
        return [
            WBStroke(tool: .pen, color: palette[0], points: squiggle),
            WBStroke(tool: .arrow, color: palette[3],
                     points: [NSPoint(x: w * 0.5, y: h * 0.3), NSPoint(x: w * 0.72, y: h * 0.55)]),
            WBStroke(tool: .rect, color: palette[1],
                     points: [NSPoint(x: w * 0.12, y: h * 0.55), NSPoint(x: w * 0.4, y: h * 0.82)]),
            WBStroke(tool: .text, color: palette[0],
                     points: [NSPoint(x: w * 0.52, y: h * 0.72)], text: "wrong value"),
            WBStroke(tool: .circle, color: palette[2],
                     points: [NSPoint(x: w * 0.76, y: h * 0.1), NSPoint(x: w * 0.94, y: h * 0.4)]),
            WBStroke(tool: .polygon, color: palette[3],
                     points: [NSPoint(x: w * 0.79, y: h * 0.6), NSPoint(x: w * 0.95, y: h * 0.68),
                              NSPoint(x: w * 0.91, y: h * 0.9), NSPoint(x: w * 0.77, y: h * 0.84)]),
            WBStroke(tool: .line, color: palette[0],
                     points: [NSPoint(x: w * 0.55, y: h * 0.06), NSPoint(x: w * 0.72, y: h * 0.22)]),
            // Over the text lines; the arrow crosses the polygon to show ink stays sharp.
            WBStroke(tool: .blurRect, color: palette[0],
                     points: [NSPoint(x: w * 0.08, y: h * 0.36), NSPoint(x: w * 0.32, y: h * 0.52)]),
            WBStroke(tool: .blurPolygon, color: palette[0],
                     points: [NSPoint(x: w * 0.54, y: h * 0.34), NSPoint(x: w * 0.7, y: h * 0.4),
                              NSPoint(x: w * 0.64, y: h * 0.56), NSPoint(x: w * 0.55, y: h * 0.5)]),
        ]
    }

    /// Deterministic 900×560 synthetic "screenshot" (explicit bitmap, not
    /// lockFocus, so pixel dims don't depend on the machine's display scale).
    static func syntheticShot() -> Data? {
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 900, pixelsHigh: 560,
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .calibratedRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        rep.size = NSSize(width: 900, height: 560)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ctx
        NSColor(white: 0.82, alpha: 1).setFill(); NSRect(x: 0, y: 0, width: 900, height: 560).fill()
        NSColor.white.setFill(); NSRect(x: 60, y: 80, width: 420, height: 320).fill()
        NSColor(white: 0.93, alpha: 1).setFill(); NSRect(x: 60, y: 400, width: 420, height: 36).fill()
        NSColor(white: 0.9, alpha: 1).setFill(); NSRect(x: 540, y: 140, width: 300, height: 296).fill()
        NSColor(white: 0.75, alpha: 1).setFill()
        for i in 0..<6 { NSRect(x: 84, y: 340 - CGFloat(i) * 36, width: 320, height: 12).fill() }
        ctx.flushGraphics()
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:])
    }
}
