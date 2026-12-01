import Foundation
import CoreGraphics

/// The panel's real shape as Android itself reports it (`dumpsys display`): the rounded
/// display corners and the camera cutout path. This is what apps inside the guest see,
/// so drawing exactly this keeps the frame honest for any AVD.
struct ScreenShape: Codable, Equatable {
    var cornerRadius: Double        // panel px
    var cutoutSpec: String?         // Android CutoutSpecification string
    var density: Double             // px per dp, for "@dp" specs

    /// Before the guest has told us anything: skin corner radius, no cutout.
    static func fallback(_ avd: AVDInfo) -> ScreenShape {
        ScreenShape(cornerRadius: avd.cornerRadiusPx, cutoutSpec: nil, density: Double(avd.density) / 160)
    }

    // MARK: - Cache (so the next launch is right from the first frame)

    private static func cacheURL(_ avd: AVDInfo) -> URL {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("DroidView", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("\(avd.id).shape.json")
    }

    static func cached(_ avd: AVDInfo) -> ScreenShape? {
        guard let d = try? Data(contentsOf: cacheURL(avd)) else { return nil }
        return try? JSONDecoder().decode(ScreenShape.self, from: d)
    }

    func save(_ avd: AVDInfo) {
        if let d = try? JSONEncoder().encode(self) { try? d.write(to: ScreenShape.cacheURL(avd)) }
    }

    // MARK: - Query the guest

    /// Runs `adb shell dumpsys display` against the emulator; nil until system_server is up.
    /// `fallbackRadius` is used when the guest declares no rounded corners (e.g. Pixel Tablet).
    static func query(serialPort: Int, fallbackRadius: Double) -> ScreenShape? {
        ADB.run(["-s", "emulator-\(serialPort)", "shell", "dumpsys", "display"], timeout: 15)
            .flatMap { parse($0, fallbackRadius: fallbackRadius) }
    }

    static func parse(_ s: String, fallbackRadius: Double) -> ScreenShape? {
        // Nothing useful until the display service is up.
        guard s.contains("DisplayDeviceInfo") else { return nil }
        // A guest that declares rounded corners also paints them: SystemUI's ScreenDecorOverlay
        // puts black corners into the very frames we stream. Its curve is fuller than a
        // continuous corner of the same radius (Pixel 9 overlay, r=132: 70 px vs 62 px in
        // from the edge, 20 px down), so clipping at that radius leaves a black wedge between
        // picture and bezel. Clip a bit wider so our curve covers theirs and stays the only edge.
        let guestRadius = firstMatch(#"RoundedCorner\{position=TopLeft, radius=(\d+)"#, in: s).flatMap(Double.init)
        let radius = guestRadius.map { $0 * guestCornerCover } ?? fallbackRadius
        let spec = firstMatch(#"cutoutSpec=\{([^}]*)\}"#, in: s)
        let density = firstMatch(#"density=\{([\d.]+)\}"#, in: s).flatMap(Double.init) ?? 1
        return ScreenShape(cornerRadius: radius, cutoutSpec: spec?.isEmpty == true ? nil : spec, density: density)
    }

    /// Continuous-corner radius per unit of guest radius that fully covers the guest's painted
    /// corner (measured on the Pixel 9 overlay: 1.15 just covers it, 1.2 leaves a margin).
    static let guestCornerCover = 1.2

    private static func firstMatch(_ pattern: String, in s: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: pattern),
              let m = re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)),
              let r = Range(m.range(at: 1), in: s) else { return nil }
        return String(s[r])
    }

    // MARK: - Cutout path

    /// The top cutout as a path in panel pixels (portrait, origin top-left, y down).
    /// Follows CutoutSpecification: x is relative to the display centre unless "@left",
    /// units are px unless "@dp"; only the part before "@bottom"/"@right" is used.
    func cutoutPath(displayWidth: Int) -> CGPath? {
        guard var spec = cutoutSpec else { return nil }
        for stop in ["@bottom", "@right"] {
            if let r = spec.range(of: stop) { spec = String(spec[..<r.lowerBound]) }
        }
        let left = spec.contains("@left")
        let k = spec.contains("@dp") ? density : 1
        spec = spec.replacingOccurrences(of: #"@[a-z_]+"#, with: " ", options: .regularExpression)
        guard let path = SVGPath.parse(spec) else { return nil }
        var t = CGAffineTransform(translationX: left ? 0 : CGFloat(displayWidth) / 2, y: 0)
            .scaledBy(x: CGFloat(k), y: CGFloat(k))
        return path.copy(using: &t)
    }
}

/// Minimal SVG path-data parser (M L H V C S Q T A Z, absolute and relative) — enough
/// for Android cutout specs, which are usually a circle made of two arcs or a pill.
enum SVGPath {
    static func parse(_ d: String) -> CGPath? {
        var tokens: [String] = []
        var cur = ""
        func flush() { if !cur.isEmpty { tokens.append(cur); cur = "" } }
        for ch in d {
            if ch.isLetter && ch != "e" && ch != "E" { flush(); tokens.append(String(ch)) }
            else if ch == "," || ch.isWhitespace { flush() }
            else if ch == "-" && !cur.isEmpty && !cur.hasSuffix("e") && !cur.hasSuffix("E") { flush(); cur = "-" }
            else if ch == "." && cur.contains(".") { flush(); cur = "." }
            else { cur.append(ch) }
        }
        flush()

        let path = CGMutablePath()
        var i = 0
        var cmd: Character = "M"
        var p = CGPoint.zero, start = CGPoint.zero, lastCtrl: CGPoint?
        func num() -> CGFloat? {
            guard i < tokens.count, let v = Double(tokens[i]) else { return nil }
            i += 1; return CGFloat(v)
        }
        while i < tokens.count {
            if let c = tokens[i].first, tokens[i].count == 1, c.isLetter { cmd = c; i += 1 }
            let rel = cmd.isLowercase
            let o = rel ? p : .zero
            switch cmd.uppercased().first! {
            case "M":
                guard let x = num(), let y = num() else { return nil }
                p = CGPoint(x: o.x + x, y: o.y + y); start = p; path.move(to: p)
                cmd = rel ? "l" : "L"; lastCtrl = nil
            case "L":
                guard let x = num(), let y = num() else { return nil }
                p = CGPoint(x: o.x + x, y: o.y + y); path.addLine(to: p); lastCtrl = nil
            case "H":
                guard let x = num() else { return nil }
                p.x = (rel ? p.x : 0) + x; path.addLine(to: p); lastCtrl = nil
            case "V":
                guard let y = num() else { return nil }
                p.y = (rel ? p.y : 0) + y; path.addLine(to: p); lastCtrl = nil
            case "C":
                guard let x1 = num(), let y1 = num(), let x2 = num(), let y2 = num(), let x = num(), let y = num() else { return nil }
                let c2 = CGPoint(x: o.x + x2, y: o.y + y2)
                p = CGPoint(x: o.x + x, y: o.y + y)
                path.addCurve(to: p, control1: CGPoint(x: o.x + x1, y: o.y + y1), control2: c2); lastCtrl = c2
            case "S":
                guard let x2 = num(), let y2 = num(), let x = num(), let y = num() else { return nil }
                let c1 = lastCtrl.map { CGPoint(x: 2 * p.x - $0.x, y: 2 * p.y - $0.y) } ?? p
                let c2 = CGPoint(x: o.x + x2, y: o.y + y2)
                p = CGPoint(x: o.x + x, y: o.y + y)
                path.addCurve(to: p, control1: c1, control2: c2); lastCtrl = c2
            case "Q":
                guard let x1 = num(), let y1 = num(), let x = num(), let y = num() else { return nil }
                let c = CGPoint(x: o.x + x1, y: o.y + y1)
                p = CGPoint(x: o.x + x, y: o.y + y)
                path.addQuadCurve(to: p, control: c); lastCtrl = c
            case "T":
                guard let x = num(), let y = num() else { return nil }
                let c = lastCtrl.map { CGPoint(x: 2 * p.x - $0.x, y: 2 * p.y - $0.y) } ?? p
                p = CGPoint(x: o.x + x, y: o.y + y)
                path.addQuadCurve(to: p, control: c); lastCtrl = c
            case "A":
                guard let rx = num(), let ry = num(), let rot = num(), let large = num(), let sweep = num(),
                      let x = num(), let y = num() else { return nil }
                let to = CGPoint(x: o.x + x, y: o.y + y)
                addArc(path, from: p, to: to, rx: rx, ry: ry, rotation: rot, large: large != 0, sweep: sweep != 0)
                p = to; lastCtrl = nil
            case "Z":
                path.closeSubpath(); p = start; lastCtrl = nil
            default:
                return nil
            }
        }
        return path.isEmpty ? nil : path
    }

    /// SVG endpoint arc → centre parameterisation (SVG spec F.6.5), drawn as an ellipse arc.
    private static func addArc(_ path: CGMutablePath, from p0: CGPoint, to p1: CGPoint,
                               rx rx0: CGFloat, ry ry0: CGFloat, rotation deg: CGFloat, large: Bool, sweep: Bool) {
        var rx = abs(rx0), ry = abs(ry0)
        guard rx > 0, ry > 0, p0 != p1 else { path.addLine(to: p1); return }
        let phi = deg * .pi / 180, cs = cos(phi), sn = sin(phi)
        let dx = (p0.x - p1.x) / 2, dy = (p0.y - p1.y) / 2
        let x1 = cs * dx + sn * dy, y1 = -sn * dx + cs * dy
        let lam = (x1 * x1) / (rx * rx) + (y1 * y1) / (ry * ry)
        if lam > 1 { rx *= sqrt(lam); ry *= sqrt(lam) }
        let num = rx * rx * ry * ry - rx * rx * y1 * y1 - ry * ry * x1 * x1
        let den = rx * rx * y1 * y1 + ry * ry * x1 * x1
        var co = sqrt(max(0, num / den))
        if large == sweep { co = -co }
        let cx1 = co * rx * y1 / ry, cy1 = -co * ry * x1 / rx
        let cx = cs * cx1 - sn * cy1 + (p0.x + p1.x) / 2
        let cy = sn * cx1 + cs * cy1 + (p0.y + p1.y) / 2
        func angle(_ ux: CGFloat, _ uy: CGFloat, _ vx: CGFloat, _ vy: CGFloat) -> CGFloat {
            atan2(ux * vy - uy * vx, ux * vx + uy * vy)
        }
        let t1 = angle(1, 0, (x1 - cx1) / rx, (y1 - cy1) / ry)
        var dt = angle((x1 - cx1) / rx, (y1 - cy1) / ry, (-x1 - cx1) / rx, (-y1 - cy1) / ry)
        if !sweep && dt > 0 { dt -= 2 * .pi } else if sweep && dt < 0 { dt += 2 * .pi }
        // Draw on a unit circle, mapped through scale/rotation/translation.
        let t = CGAffineTransform(translationX: cx, y: cy).rotated(by: phi).scaledBy(x: rx, y: ry)
        let n = max(1, Int(ceil(abs(dt) / (.pi / 2))))
        let step = dt / CGFloat(n)
        var a = t1
        for _ in 0..<n {
            // Cubic approximation of each ≤90° segment.
            let k = 4 / 3 * tan(step / 4)
            let c1 = CGPoint(x: cos(a) - k * sin(a), y: sin(a) + k * cos(a)).applying(t)
            let b = a + step
            let c2 = CGPoint(x: cos(b) + k * sin(b), y: sin(b) - k * cos(b)).applying(t)
            let e = CGPoint(x: cos(b), y: sin(b)).applying(t)
            path.addCurve(to: e, control1: c1, control2: c2)
            a = b
        }
    }
}
