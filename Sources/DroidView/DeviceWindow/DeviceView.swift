import AppKit
import QuartzCore

/// Draws the phone (frame, bezel, camera hole, side buttons) and the live screen,
/// and turns mouse, trackpad and keyboard input into touches and key events.
final class DeviceView: NSView {
    let avd: AVDInfo
    weak var client: EmulatorClient?
    /// Clicks on the side buttons: "Power", "AudioVolumeUp", "AudioVolumeDown".
    var onHardwareKey: (String) -> Void = { _ in }

    /// Points per panel pixel for the screen.
    private(set) var pixelScale: CGFloat = 1
    /// Device turn in quarter turns counter-clockwise, as reported by the emulator.
    private(set) var quarterTurns = 0

    /// Display corners and camera cutout as the guest reports them (cached between runs).
    private(set) var shape: ScreenShape

    // Portrait geometry, in points, relative to the device's own top-left corner.
    private var screenSize = CGSize.zero
    /// Points per dp: the unit `Body` is expressed in (Simulator's chrome is in points
    /// at 100%, so 1 dp here = 1 pt there).
    private var u: CGFloat = 0

    private let device = CALayer()       // portrait-oriented body, rotated as a whole
    private let buttons = CALayer()
    private let bands = CALayer()        // outline, highlight and frame rings
    private let bezelLayer = CALayer()
    private let screen = CALayer()       // axis-aligned, shows upright frames
    private let overlay = CALayer()      // rotated with the device, above the screen
    private let cutout = CAShapeLayer()
    private let flash = CALayer()
    private let spinner = NSProgressIndicator()
    private let statusLabel = NSTextField(labelWithString: "")

    private var hasFrame = false
    private var fingerDown = false
    private var scrollAnchor: CGPoint?   // natural px where a trackpad scroll put its finger
    private var scrollPos = CGPoint.zero
    private var pinchCenter: CGPoint?
    private var pinchSpread: CGFloat = 0
    private var heldModifiers: Set<UInt16> = []
    private var hoveredButton: [String]?   // keys of the side button under the pointer
    private var pressedKeys: [String]?

    init(avd: AVDInfo) {
        self.avd = avd
        shape = ScreenShape.cached(avd) ?? .fallback(avd)
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = false

        device.addSublayer(buttons)

        device.addSublayer(bands)
        bezelLayer.backgroundColor = NSColor.black.cgColor
        bezelLayer.cornerCurve = .continuous
        device.addSublayer(bezelLayer)

        screen.backgroundColor = NSColor.black.cgColor
        screen.masksToBounds = true
        screen.contentsGravity = .resize
        screen.minificationFilter = .trilinear
        screen.magnificationFilter = .linear

        cutout.fillColor = NSColor.black.cgColor
        overlay.addSublayer(cutout)

        flash.backgroundColor = NSColor.white.cgColor
        flash.opacity = 0

        layer?.addSublayer(device)
        layer?.addSublayer(screen)
        layer?.addSublayer(overlay)
        screen.addSublayer(flash)

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.appearance = NSAppearance(named: .darkAqua)
        spinner.startAnimation(nil)
        addSubview(spinner)
        statusLabel.textColor = NSColor(white: 0.6, alpha: 1)
        statusLabel.font = .systemFont(ofSize: 12, weight: .medium)
        statusLabel.alignment = .center
        statusLabel.stringValue = "Starting \(avd.name)…"
        addSubview(statusLabel)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // MARK: - Geometry

    /// Simulator's phone chrome (DeviceKit phone11.devicechrome, measured off its PDFs),
    /// in dp. Only the corner radius is adapted: it follows the guest's display corners,
    /// concentric with the screen, the way Simulator's 80 pt = screen radius + inset.
    enum Body {
        /// Visible outer edge → screen, the same on every side.
        static let inset: CGFloat = 16
        /// Rings from the outer edge in: (width, white level, alpha). The rest is black bezel.
        static let rings: [(CGFloat, CGFloat, CGFloat)] = [
            (1, 0, 0.15),            // soft outer line
            (1, 144 / 255, 1),       // highlight
            (5, 57 / 255, 1),        // frame
        ]
        /// Simulator's buttons are 16 pt wide and sit under the body: offset "normal" shows
        /// ~2 pt, "rollover" (hover) slides them 5 pt further out.
        static let buttonWidth: CGFloat = 16
        static let buttonOut: CGFloat = 2
        static let buttonHoverOut: CGFloat = 7
        /// (face, end highlight, under-highlight) grey levels; "Dn" images are lighter.
        static let buttonUp: (CGFloat, CGFloat, CGFloat) = (57 / 255, 106 / 255, 42 / 255)
        static let buttonDown: (CGFloat, CGFloat, CGFloat) = (66 / 255, 111 / 255, 50 / 255)
    }

    /// A hardware key on the body's edge, in the panel's natural orientation.
    struct SideKey {
        enum Edge { case top, right, bottom, left }
        let edge: Edge
        /// Start and length as fractions of that edge (from the top for side edges,
        /// from the left for top/bottom).
        let start: CGFloat
        let length: CGFloat
        /// One key, or two halves of a rocker (first = upper/left half).
        let keys: [String]

        /// Where the keys sit on this model. Skins only draw the bezel, so this is a table:
        /// Pixel phones have power above the volume rocker on the right edge; tablets
        /// (landscape panel) have power on the top edge and volume on the right edge.
        static func layout(for avd: AVDInfo) -> [SideKey] {
            if avd.width > avd.height {
                return [
                    SideKey(edge: .top, start: 0.075, length: 0.085, keys: ["Power"]),
                    SideKey(edge: .right, start: 0.12, length: 0.17, keys: ["AudioVolumeUp", "AudioVolumeDown"]),
                ]
            }
            return [
                SideKey(edge: .right, start: 0.2722, length: 0.0774, keys: ["Power"]),
                SideKey(edge: .right, start: 0.3955, length: 0.1430, keys: ["AudioVolumeUp", "AudioVolumeDown"]),
            ]
        }

        var vertical: Bool { edge == .left || edge == .right }

        /// The key's rect in body coordinates (y down), sticking `out` beyond the edge.
        func frame(body: CGSize, thickness: CGFloat, out: CGFloat) -> CGRect {
            switch edge {
            case .right: return CGRect(x: body.width + out - thickness, y: body.height * start, width: thickness, height: body.height * length)
            case .left: return CGRect(x: -out, y: body.height * start, width: thickness, height: body.height * length)
            case .top: return CGRect(x: body.width * start, y: -out, width: body.width * length, height: thickness)
            case .bottom: return CGRect(x: body.width * start, y: body.height + out - thickness, width: body.width * length, height: thickness)
            }
        }
    }

    private lazy var sideKeys = SideKey.layout(for: avd)

    /// Device size in points, portrait, for a given screen scale (points per dp).
    static func portraitSize(avd: AVDInfo, scale: CGFloat) -> CGSize {
        let s = avd.dpSize
        let i = 2 * Body.inset * scale
        return CGSize(width: s.width * scale + i, height: s.height * scale + i)
    }

    /// Size this view needs in its current orientation.
    func fittingSize(scale: CGFloat) -> CGSize {
        let p = DeviceView.portraitSize(avd: avd, scale: scale)
        return quarterTurns % 2 == 0 ? p : CGSize(width: p.height, height: p.width)
    }

    func apply(scale: CGFloat) {
        let dp = avd.dpSize
        screenSize = CGSize(width: dp.width * scale, height: dp.height * scale)
        pixelScale = screenSize.width / CGFloat(avd.width)
        u = scale
        needsLayout = true
    }

    /// New panel shape from the guest; redraws corners and cutout.
    func setShape(_ s: ScreenShape) {
        guard s != shape else { return }
        shape = s
        needsLayout = true
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layoutDevice()
        CATransaction.commit()

        let c = CGPoint(x: bounds.midX, y: bounds.midY)
        spinner.sizeToFit()
        spinner.frame.origin = CGPoint(x: c.x - spinner.frame.width / 2, y: c.y - 24)
        statusLabel.sizeToFit()
        statusLabel.frame = CGRect(x: c.x - 150, y: c.y + 4, width: 300, height: statusLabel.frame.height)
    }

    private func layoutDevice() {
        let inset = Body.inset * u
        let body = CGSize(width: screenSize.width + 2 * inset, height: screenSize.height + 2 * inset)
        let bodyRect = CGRect(origin: .zero, size: body)
        let screenR = CGFloat(shape.cornerRadius) * pixelScale
        let outerR = screenR + inset

        for l in [device, overlay] {
            l.transform = CATransform3DIdentity
            l.bounds = bodyRect
            l.position = CGPoint(x: bounds.midX, y: bounds.midY)
        }

        bands.frame = bodyRect
        bands.sublayers?.forEach { $0.removeFromSuperlayer() }
        var d: CGFloat = 0
        // Apple's continuous (superellipse-like) corners, as in Simulator's chrome PDFs:
        // each ring is a bordered layer so Core Animation draws the continuous curve.
        for (w, white, alpha) in Body.rings {
            let bw = w * u
            let ring = CALayer()
            ring.frame = bodyRect.insetBy(dx: d, dy: d)
            ring.cornerRadius = max(0, outerR - d)
            ring.cornerCurve = .continuous
            ring.borderWidth = bw
            ring.borderColor = NSColor(white: white, alpha: alpha).cgColor
            bands.addSublayer(ring)
            d += bw
        }
        bezelLayer.frame = bodyRect.insetBy(dx: d, dy: d)
        bezelLayer.cornerRadius = max(0, outerR - d)

        layoutSideButtons(body: body)

        // Camera cutout exactly as the guest describes it: a plain black shape.
        var t = CGAffineTransform(translationX: inset, y: inset).scaledBy(x: pixelScale, y: pixelScale)
        cutout.path = shape.cutoutPath(displayWidth: avd.width).flatMap { $0.copy(using: &t) }

        // Rotate body and overlay; the screen stays axis-aligned and gets upright pixels.
        // The view is flipped (y down), so a negative angle turns counter-clockwise on screen.
        let t3 = CATransform3DMakeRotation(-CGFloat(quarterTurns) * .pi / 2, 0, 0, 1)
        device.transform = t3
        overlay.transform = t3

        let sw = quarterTurns % 2 == 0 ? screenSize.width : screenSize.height
        let sh = quarterTurns % 2 == 0 ? screenSize.height : screenSize.width
        screen.frame = CGRect(x: bounds.midX - sw / 2, y: bounds.midY - sh / 2, width: sw, height: sh)
        screen.cornerRadius = screenR
        screen.cornerCurve = .continuous
        flash.frame = screen.bounds
    }

    private func layoutSideButtons(body: CGSize) {
        buttons.sublayers?.forEach { $0.removeFromSuperlayer() }
        for i in sideKeys.indices {
            let b = CALayer()
            b.cornerRadius = 1.5 * u
            b.cornerCurve = .continuous
            b.borderWidth = max(0.5, 0.5 * u)
            b.borderColor = NSColor(white: 0, alpha: 0.15).cgColor
            b.masksToBounds = true
            for name in ["hi", "lo"] {   // light lip and dark line at both ends, as in the PDFs
                for end in ["start", "end"] {
                    let l = CALayer()
                    l.name = "\(name)-\(end)"
                    b.addSublayer(l)
                }
            }
            b.setValue(i, forKey: "index")
            b.setValue(NSValue(size: body), forKey: "body")
            buttons.addSublayer(b)
            styleButton(b)
        }
    }

    private func sideKey(_ b: CALayer) -> SideKey? {
        (b.value(forKey: "index") as? Int).flatMap { $0 < sideKeys.count ? sideKeys[$0] : nil }
    }

    /// Places and colours a side button for its current hover/pressed state.
    private func styleButton(_ b: CALayer) {
        guard let k = sideKey(b), let body = (b.value(forKey: "body") as? NSValue)?.sizeValue else { return }
        let out = (hoveredButton == k.keys ? Body.buttonHoverOut : Body.buttonOut) * u
        b.frame = k.frame(body: body, thickness: Body.buttonWidth * u, out: out)
        let c = pressedKeys == k.keys ? Body.buttonDown : Body.buttonUp
        b.backgroundColor = NSColor(white: c.0, alpha: 1).cgColor
        let r = b.bounds
        for l in b.sublayers ?? [] {
            let hi = l.name?.hasPrefix("hi") == true
            let atStart = l.name?.hasSuffix("start") == true
            let d: CGFloat = (hi ? 1 : 2) * u
            let along = k.vertical ? r.height : r.width
            let pos = atStart ? d : along - d - 1 * u
            l.frame = k.vertical ? CGRect(x: 0, y: pos, width: r.width, height: 1 * u)
                                 : CGRect(x: pos, y: 0, width: 1 * u, height: r.height)
            l.backgroundColor = NSColor(white: hi ? c.1 : c.2, alpha: 1).cgColor
        }
    }

    private func updateButtons(animated: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(!animated)
        CATransaction.setAnimationDuration(0.18)
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
        buttons.sublayers?.forEach(styleButton)
        CATransaction.commit()
    }

    // MARK: - Hover (side buttons slide out, like Simulator's "rollover")

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    override func mouseMoved(with e: NSEvent) { setHover(buttonKeys(at: viewPoint(e))) }
    override func mouseExited(with e: NSEvent) { setHover(nil) }

    private func setHover(_ keys: [String]?) {
        guard keys != hoveredButton else { return }
        hoveredButton = keys
        updateButtons(animated: true)
    }

    /// Side button under a point: its visible part plus a margin outside the body,
    /// so it can be caught before it has slid out.
    private func buttonKeys(at p: CGPoint) -> [String]? {
        for b in buttons.sublayers ?? [] {
            guard let k = sideKey(b) else { continue }
            let local = b.convert(p, from: layer)
            let r = b.bounds
            let reach = (Body.buttonHoverOut + 10) * u, inside = (Body.buttonHoverOut + 4) * u
            let hit: CGRect
            switch k.edge {
            case .right: hit = CGRect(x: r.maxX - inside, y: r.minY, width: reach, height: r.height)
            case .left: hit = CGRect(x: r.minX - (reach - inside), y: r.minY, width: reach, height: r.height)
            case .top: hit = CGRect(x: r.minX, y: r.minY - (reach - inside), width: r.width, height: reach)
            case .bottom: hit = CGRect(x: r.minX, y: r.maxY - inside, width: r.width, height: reach)
            }
            if hit.contains(local) { return k.keys }
        }
        return nil
    }

    // MARK: - Frames

    func show(_ f: Frame) {
        let turns: Int
        switch f.rotation {
        case .landscape: turns = 1
        case .reversePortrait: turns = 2
        case .reverseLandscape: turns = 3
        default: turns = 0
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        screen.contents = f.surface
        CATransaction.commit()
        if !hasFrame {
            hasFrame = true
            spinner.stopAnimation(nil)
            spinner.isHidden = true
            statusLabel.isHidden = true
        }
        if turns != quarterTurns {
            quarterTurns = turns
            (window?.windowController as? DeviceWindowController)?.orientationChanged()
        }
    }

    func showStatus(_ text: String, busy: Bool) {
        statusLabel.stringValue = text
        statusLabel.isHidden = false
        spinner.isHidden = !busy
        if busy { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        if !busy { screen.contents = nil; hasFrame = false }
        needsLayout = true
    }

    func flashScreen() {
        let a = CABasicAnimation(keyPath: "opacity")
        a.fromValue = 0.85
        a.toValue = 0
        a.duration = 0.45
        a.timingFunction = CAMediaTimingFunction(name: .easeOut)
        flash.add(a, forKey: "flash")
    }

    // MARK: - Coordinates

    /// View point → panel pixel in the natural (portrait) frame, nil outside the screen.
    private func panelPoint(_ p: CGPoint, clamp: Bool = false) -> CGPoint? {
        // `device` carries the rotation, so converting into it undoes any turn.
        let local = device.convert(p, from: layer)
        var x = (local.x - Body.inset * u) / pixelScale
        var y = (local.y - Body.inset * u) / pixelScale
        let w = CGFloat(avd.width), h = CGFloat(avd.height)
        if clamp {
            x = min(max(x, 0), w - 1)
            y = min(max(y, 0), h - 1)
        } else if x < 0 || y < 0 || x >= w || y >= h {
            return nil
        }
        return CGPoint(x: x, y: y)
    }

    private func viewPoint(_ e: NSEvent) -> CGPoint { convert(e.locationInWindow, from: nil) }

    // MARK: - Mouse = one finger

    override func mouseDown(with e: NSEvent) {
        window?.makeFirstResponder(self)
        let v = viewPoint(e)
        guard let p = panelPoint(v) else {
            if let key = hardwareKey(at: v) {
                pressedButton(key)
            } else if startsEdgeSwipe(at: v), let q = panelPoint(v, clamp: true) {
                // A drag from the side or bottom bezel is a finger coming in from the
                // screen edge: Android's back, home and recents gestures start there.
                fingerDown = true
                client?.mouse(x: Int(q.x), y: Int(q.y), down: true)
            } else {
                window?.performDrag(with: e)   // grabbing the top bezel moves the window
            }
            return
        }
        fingerDown = true
        client?.mouse(x: Int(p.x), y: Int(p.y), down: true)
    }

    override func mouseDragged(with e: NSEvent) {
        guard fingerDown, let p = panelPoint(viewPoint(e), clamp: true) else { return }
        client?.mouse(x: Int(p.x), y: Int(p.y), down: true)
    }

    override func mouseUp(with e: NSEvent) {
        if pressedKeys != nil {
            pressedKeys = nil
            updateButtons(animated: false)
        }
        guard fingerDown else { return }
        fingerDown = false
        let p = panelPoint(viewPoint(e), clamp: true) ?? .zero
        client?.mouse(x: Int(p.x), y: Int(p.y), down: false)
    }

    /// On the phone body but outside the screen, anywhere except above it (as shown, so
    /// "bottom" follows the turn like Android's navigation bar does).
    private func startsEdgeSwipe(at p: CGPoint) -> Bool {
        device.contains(device.convert(p, from: layer)) && p.y >= screen.frame.minY
    }

    private func hardwareKey(at p: CGPoint) -> String? {
        for b in buttons.sublayers ?? [] {
            guard let k = sideKey(b), buttonKeys(at: p) == k.keys else { continue }
            let local = b.convert(p, from: layer)
            let first = k.vertical ? local.y < b.bounds.midY : local.x < b.bounds.midX
            return k.keys.count == 1 ? k.keys[0] : (first ? k.keys[0] : k.keys[1])
        }
        return nil
    }

    private func pressedButton(_ key: String) {
        onHardwareKey(key)
        pressedKeys = sideKeys.first { $0.keys.contains(key) }?.keys
        updateButtons(animated: false)
    }

    // Right click = Back, like a mouse plugged into a phone.
    override func rightMouseDown(with e: NSEvent) {
        if panelPoint(viewPoint(e)) != nil { client?.key(named: "GoBack") }
    }

    // MARK: - Trackpad scroll = drag, pinch = two fingers

    override func scrollWheel(with e: NSEvent) {
        guard let p = panelPoint(viewPoint(e), clamp: true) else { return }
        // Scroll deltas follow content (natural scrolling), finger moves the same way.
        let k = 1 / pixelScale
        let d = rotateDelta(CGPoint(x: e.scrollingDeltaX * k, y: e.scrollingDeltaY * k))

        if e.hasPreciseScrollingDeltas {
            if e.phase == .began || (scrollAnchor == nil && e.phase == .changed) {
                scrollAnchor = p
                scrollPos = p
                client?.mouse(x: Int(p.x), y: Int(p.y), down: true)
            }
            if e.phase == .changed, scrollAnchor != nil {
                scrollPos.x += d.x
                scrollPos.y += d.y
                client?.mouse(x: Int(scrollPos.x), y: Int(scrollPos.y), down: true)
            }
            if e.phase == .ended || e.phase == .cancelled, scrollAnchor != nil {
                client?.mouse(x: Int(scrollPos.x), y: Int(scrollPos.y), down: false)
                scrollAnchor = nil
            }
            // Momentum events are ignored: Android flings from the release velocity itself.
        } else {
            // Wheel mouse: a short drag per notch.
            let step = rotateDelta(CGPoint(x: e.scrollingDeltaX * 40, y: e.scrollingDeltaY * 40))
            let c = client
            c?.mouse(x: Int(p.x), y: Int(p.y), down: true)
            c?.mouse(x: Int(p.x + step.x * 0.5), y: Int(p.y + step.y * 0.5), down: true)
            c?.mouse(x: Int(p.x + step.x), y: Int(p.y + step.y), down: true)
            c?.mouse(x: Int(p.x + step.x), y: Int(p.y + step.y), down: false)
        }
    }

    /// A screen-space delta expressed in the panel's natural frame.
    private func rotateDelta(_ d: CGPoint) -> CGPoint {
        switch quarterTurns {
        case 1: return CGPoint(x: -d.y, y: d.x)
        case 2: return CGPoint(x: -d.x, y: -d.y)
        case 3: return CGPoint(x: d.y, y: -d.x)
        default: return d
        }
    }

    override func magnify(with e: NSEvent) {
        switch e.phase {
        case .began:
            guard let p = panelPoint(viewPoint(e)) else { return }
            pinchCenter = p
            pinchSpread = CGFloat(avd.width) * 0.12
            sendPinch(down: true)
        case .changed:
            guard pinchCenter != nil else { return }
            pinchSpread = max(10, pinchSpread * (1 + e.magnification))
            sendPinch(down: true)
        default:
            guard pinchCenter != nil else { return }
            sendPinch(down: false)
            pinchCenter = nil
        }
    }

    private func sendPinch(down: Bool) {
        guard let c = pinchCenter else { return }
        let w = CGFloat(avd.width) - 1, h = CGFloat(avd.height) - 1
        func clampX(_ v: CGFloat) -> Int { Int(min(max(v, 0), w)) }
        let y = Int(min(max(c.y, 0), h))
        client?.touches([
            (id: 1, x: clampX(c.x - pinchSpread), y: y, down: down),
            (id: 2, x: clampX(c.x + pinchSpread), y: y, down: down),
        ])
    }

    // MARK: - Keyboard

    override func keyDown(with e: NSEvent) {
        guard let code = macToEvdev[e.keyCode] else { return }
        client?.key(evdev: code, down: true)
    }

    override func keyUp(with e: NSEvent) {
        guard let code = macToEvdev[e.keyCode] else { return }
        client?.key(evdev: code, down: false)
    }

    override func flagsChanged(with e: NSEvent) {
        guard modifierKeyCodes.contains(e.keyCode), let code = macToEvdev[e.keyCode] else { return }
        let down = !heldModifiers.contains(e.keyCode)
        if down { heldModifiers.insert(e.keyCode) } else { heldModifiers.remove(e.keyCode) }
        client?.key(evdev: code, down: down)
    }

    /// Release anything still held when focus leaves, so Shift doesn't stay stuck in Android.
    func releaseHeldKeys() {
        for k in heldModifiers { if let c = macToEvdev[k] { client?.key(evdev: c, down: false) } }
        heldModifiers.removeAll()
        if fingerDown { fingerDown = false; client?.mouse(x: 0, y: 0, down: false) }
    }

    override var mouseDownCanMoveWindow: Bool { false }
}
