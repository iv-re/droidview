import SwiftUI

/// A frame from a device window and the device's turn (quarter turns counter-clockwise).
struct ScreenFrame {
    let image: CGImage
    let quarterTurns: Int
}

/// The device drawn exactly like its window does it (same rings, bezel, cutout and
/// hardware keys, scaled down and turned the same way), with the live screen when
/// DroidView shows that device.
struct PhonePreview: View {
    let avd: AVDInfo
    var screen: ScreenFrame?

    var body: some View {
        let shape = ScreenShape.cached(avd) ?? .fallback(avd)
        let dp = avd.dpSize
        let inset = DeviceView.Body.inset
        let natural = CGSize(width: dp.width + 2 * inset, height: dp.height + 2 * inset)   // device-window points
        let turns = ((screen?.quarterTurns ?? 0) % 4 + 4) % 4
        let shown = turns % 2 == 0 ? natural : CGSize(width: natural.height, height: natural.width)
        let margin: CGFloat = 2   // room for the keys peeking out
        Canvas { ctx, size in
            let u = min((size.width - 2 * margin) / shown.width, (size.height - 2 * margin) / shown.height)
            let body = CGSize(width: natural.width * u, height: natural.height * u)
            let k = (dp.width * u) / CGFloat(avd.width)   // points per panel pixel
            let screenR = CGFloat(shape.cornerRadius) * k
            let outerR = screenR + inset * u
            let center = CGPoint(x: size.width / 2, y: size.height / 2)

            // Body in its natural orientation, turned like the window turns it
            // (negative angle = counter-clockwise with y down).
            var turned = ctx
            turned.translateBy(x: center.x, y: center.y)
            turned.rotate(by: .degrees(-90 * Double(turns)))
            turned.translateBy(x: -body.width / 2, y: -body.height / 2)

            for key in DeviceView.SideKey.layout(for: avd) {
                let r = key.frame(body: body, thickness: DeviceView.Body.buttonWidth * u,
                                  out: max(DeviceView.Body.buttonOut * u, 1))
                turned.fill(Path(roundedRect: r, cornerRadius: 1.5 * u, style: .continuous),
                            with: .color(Color(white: DeviceView.Body.buttonUp.0)))
            }
            var d: CGFloat = 0
            let rect = CGRect(origin: .zero, size: body)
            for (w, white, alpha) in DeviceView.Body.rings {
                turned.fill(Path(roundedRect: rect.insetBy(dx: d, dy: d), cornerRadius: max(0, outerR - d), style: .continuous),
                            with: .color(Color(white: white).opacity(alpha == 0.15 ? 0.35 : alpha)))
                d += max(w * u, w == 5 ? 1.5 : 0.5)
            }
            turned.fill(Path(roundedRect: rect.insetBy(dx: d, dy: d), cornerRadius: max(0, outerR - d), style: .continuous),
                        with: .color(.black))
            let panel = rect.insetBy(dx: inset * u, dy: inset * u)
            turned.fill(Path(roundedRect: panel, cornerRadius: screenR, style: .continuous), with: .color(Color(white: 0.07)))

            // Screen pixels arrive upright for the current turn: draw them axis-aligned.
            let sw = turns % 2 == 0 ? panel.width : panel.height
            let sh = turns % 2 == 0 ? panel.height : panel.width
            let screenRect = CGRect(x: center.x - sw / 2, y: center.y - sh / 2, width: sw, height: sh)
            if let img = screen?.image,
               abs(CGFloat(img.width) / CGFloat(img.height) - sw / sh) < 0.05 {
                ctx.drawLayer { l in
                    l.clip(to: Path(roundedRect: screenRect, cornerRadius: screenR, style: .continuous))
                    l.draw(Image(decorative: img, scale: 1), in: screenRect)
                }
            }

            if let cut = shape.cutoutPath(displayWidth: avd.width) {
                let t = CGAffineTransform(translationX: panel.minX, y: panel.minY).scaledBy(x: k, y: k)
                turned.fill(Path(cut).applying(t), with: .color(.black))
            }
        }
        .aspectRatio(shown.width / shown.height, contentMode: .fit)
        .accessibilityLabel(avd.name)
    }
}
