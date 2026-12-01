import AppKit
import IOSurface

/// A regular titled window, like Simulator's: transparent background, the system toolbar
/// (glass capsule on macOS 26) with the real traffic lights and title/subtitle, and the
/// phone drawn in the content below it.
final class DeviceWindow: NSWindow {}

/// Places the phone under the titlebar of the full-size content view.
///
/// The dark plate on top is the window's real titlebar (not transparent), with its bottom
/// corners rounded — that is what Simulator does, and it gives exactly the same colour
/// (sRGB 40 in every state) and the same bright top rim.
final class RootView: NSView {
    let device: DeviceView
    static let gap: CGFloat = 12
    /// The window (and so the titlebar plate) is a bit wider than the phone body;
    /// the side buttons live in that margin.
    static let overhang: CGFloat = 10
    /// Below this window width the toolbar switches to Simulator's compact layout:
    /// one-line title on top, buttons centred on a second row.
    /// Starts at the measured width where "Pixel 9 / Android 15" + 3 buttons stop fitting;
    /// raised at runtime if the toolbar still overflows (longer AVD names).
    var compactWidth: CGFloat = 0

    var compact = false { didSet { needsLayout = true } }
    var styled = false

    init(device: DeviceView) {
        self.device = device
        super.init(frame: .zero)
        addSubview(device)
    }

    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }

    /// Visible titlebar height: unified toolbar 52 pt, expanded (compact) 76 pt.
    static func chromeHeight(compact: Bool) -> CGFloat { compact ? 76 : 52 }

    func isCompact(width: CGFloat) -> Bool { width < compactWidth }

    func contentSize(device: CGSize) -> CGSize {
        // Whole points: the window server rounds the frame anyway, and the compact/unified
        // decision must see the same width here as in windowDidResize.
        let w = (device.width + 2 * RootView.overhang).rounded()
        return CGSize(width: w, height: (RootView.chromeHeight(compact: isCompact(width: w)) + RootView.gap + device.height).rounded())
    }

    override func layout() {
        super.layout()
        let top = RootView.chromeHeight(compact: compact) + RootView.gap
        // Full width: the side margins belong to the device view so the side buttons can
        // slide out into them and still get hover and clicks. The body stays centred.
        device.frame = CGRect(x: 0, y: top, width: bounds.width, height: bounds.height - top)
    }
}

private extension NSToolbarItem.Identifier {
    static let back = Self("back"), home = Self("home"), shot = Self("screenshot"), rotate = Self("rotate"),
        controls = Self("controls")
}

final class DeviceWindowController: NSWindowController, NSWindowDelegate, NSToolbarDelegate {
    let avd: AVDInfo
    private let deviceView: DeviceView
    private let root: RootView
    private var scale: CGFloat = 1
    private var fitScale: CGFloat = 1

    /// Main thread only.
    private var client: EmulatorClient?
    /// adb serial of the device ("emulator-5554"), once connected.
    private var adbSerial: String?
    private let launcher = EmulatorLauncher()
    /// Set on main when the window closes; read by the connect and shape queues.
    private let closingLock = NSLock()
    private var _closing = false
    private var closing: Bool { closingLock.withLock { _closing } }
    private var rotationDegrees: Double = 0

    // Frames come from a NIO thread; only the newest one is handed to the main thread.
    private let frameLock = NSLock()
    private var pendingFrame: Frame?
    private var frameScheduled = false

    /// Newest screen image and how the device is turned, for the Devices window's thumbnail.
    private(set) var lastSurface: IOSurface?
    var lastScreen: ScreenFrame? { lastSurface?.makeImage().map { ScreenFrame(image: $0, quarterTurns: deviceView.quarterTurns) } }

    private var lastPasteboardCount = NSPasteboard.general.changeCount
    private var lastGuestClip = ""

    /// Extra emulator flags for a boot we start (cold boot, wipe data).
    private let launchArgs: [String]

    init(avd: AVDInfo, launchArgs: [String] = []) {
        self.avd = avd
        self.launchArgs = launchArgs
        deviceView = DeviceView(avd: avd)
        root = RootView(device: deviceView)

        let win = DeviceWindow(contentRect: .zero,
                               styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                               backing: .buffered, defer: false)
        win.title = avd.name
        win.subtitle = avd.osLabel
        win.titlebarAppearsTransparent = false
        win.isOpaque = false
        win.backgroundColor = .clear
        win.hasShadow = true
        win.isMovableByWindowBackground = true
        win.collectionBehavior = [.fullScreenNone]
        win.appearance = NSAppearance(named: .darkAqua)
        win.contentView = root
        super.init(window: win)
        win.delegate = self

        let tb = NSToolbar(identifier: "device")
        tb.delegate = self
        tb.displayMode = .iconOnly
        tb.allowsUserCustomization = false
        win.toolbar = tb
        // Simulator does the same (private NSToolbar setter): without it the inline title
        // reserves ~160 pt and the buttons stop fitting long before the window looks narrow.
        let sel = NSSelectorFromString("setMinimumInlineWindowTitleWidth:")
        if tb.responds(to: sel) {
            tb.setValue(Self.titleTextWidth(avd), forKey: "minimumInlineWindowTitleWidth")
        }
        root.compactWidth = Self.unifiedMinWidth(avd)
        win.toolbarStyle = .unified

        deviceView.onHardwareKey = { [weak self] key in self?.client?.key(named: key) }

        fitScale = computeFitScale()
        scale = fitScale
        applyScale(keepTopCenter: false)
        updateToolbarStyle()
        win.center()
    }

    // MARK: - Toolbar

    /// Width of the inline title block (bold name over the OS version).
    static func titleTextWidth(_ avd: AVDInfo) -> CGFloat {
        let name = (avd.name as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 15, weight: .bold)]).width
        let os = (avd.osLabel as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 13)]).width
        // + the title view's own insets (16 leading, ~8 trailing).
        return ceil(max(name, os)) + 26
    }

    /// Narrowest unified window: traffic lights (92) + title + the button group with its
    /// trailing margin (~43 per button + 4). Below it Simulator switches to the two-row layout.
    static func unifiedMinWidth(_ avd: AVDInfo) -> CGFloat { 92 + titleTextWidth(avd) + 4 + 43 * CGFloat(buttons.count) }
    static let buttons: [NSToolbarItem.Identifier] = [.back, .home, .shot, .rotate, .controls]

    func toolbarDefaultItemIdentifiers(_ t: NSToolbar) -> [NSToolbarItem.Identifier] {
        Self.buttons
    }

    func toolbarAllowedItemIdentifiers(_ t: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(t) + [.flexibleSpace]
    }

    func toolbar(_ t: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier, willBeInsertedIntoToolbar: Bool) -> NSToolbarItem? {
        let spec: [NSToolbarItem.Identifier: (String, String, Selector)] = [
            .back: ("arrow.backward", "Back", #selector(back)),
            .home: ("house", "Home", #selector(home)),
            .shot: ("camera.on.rectangle", "Save Screen", #selector(screenshot)),
            .rotate: ("rotate.right", "Rotate", #selector(rotateRight)),
            .controls: ("slider.horizontal.3", "Extended Controls", #selector(showControls)),
        ]
        guard let (symbol, label, action) = spec[id] else { return nil }
        let item = NSToolbarItem(itemIdentifier: id)
        item.label = label
        item.toolTip = label
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        item.isBordered = true
        item.target = self
        item.action = action
        return item
    }

    required init?(coder: NSCoder) { fatalError() }

    // MARK: - Sizing

    private func computeFitScale() -> CGFloat {
        let visible = (window?.screen ?? NSScreen.main)?.visibleFrame.size ?? CGSize(width: 1440, height: 900)
        let unit = root.contentSize(device: deviceView.fittingSize(scale: 1))
        let chromeH = unit.height - DeviceView.portraitSize(avd: avd, scale: 1).height
        let byHeight = (visible.height * 0.94 - chromeH) / DeviceView.portraitSize(avd: avd, scale: 1).height
        return min(1, max(0.35, byHeight))
    }

    private func applyScale(keepTopCenter: Bool) {
        guard let win = window else { return }
        deviceView.apply(scale: scale)
        let size = root.contentSize(device: deviceView.fittingSize(scale: scale))
        var f = win.frame
        let topCenter = CGPoint(x: f.midX, y: f.maxY)
        f.size = size
        if keepTopCenter {
            f.origin = CGPoint(x: topCenter.x - size.width / 2, y: topCenter.y - size.height)
        }
        win.setFrame(f, display: true, animate: false)
        let minScale: CGFloat = 0.3
        win.minSize = root.contentSize(device: deviceView.fittingSize(scale: minScale))
        win.maxSize = root.contentSize(device: deviceView.fittingSize(scale: 2))
    }

    /// Green button and ⌘1/⌘2: physical size (1 dp = 1 pt) or fit to screen.
    func toggleSize() {
        scale = abs(scale - 1) < 0.01 ? fitScale : 1
        applyScale(keepTopCenter: true)
    }

    func setScale(_ s: CGFloat) {
        scale = s
        applyScale(keepTopCenter: true)
    }

    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        // Keep the device proportions while the toolbar keeps its fixed height.
        let unit = deviceView.fittingSize(scale: 1)
        let chromeW = 2 * RootView.overhang
        let s = max(0.3, min(2, (frameSize.width - chromeW) / unit.width))
        scale = s
        deviceView.apply(scale: s)
        return root.contentSize(device: deviceView.fittingSize(scale: s))
    }

    func orientationChanged() {
        applyScale(keepTopCenter: true)
    }

    // MARK: - Lifecycle

    func start() {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in self?.connect() }
    }

    /// Ask the guest for its real display corners and cutout, then redraw and cache it.
    /// Only after boot completes (before that the device's emulation overlay, which sets
    /// the real corner radius, may not be applied yet), and then for another minute in
    /// case the overlay lands a little later.
    private func fetchScreenShape(serialPort: Int) {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let deadline = Date().addingTimeInterval(240)
            var booted: Date?
            var last: ScreenShape?
            while Date() < deadline {
                guard let self, !self.closing else { return }
                if booted == nil, ADB.bootCompleted("emulator-\(serialPort)") { booted = Date() }
                if let b = booted {
                    if let s = ScreenShape.query(serialPort: serialPort, fallbackRadius: self.avd.cornerRadiusPx), s != last {
                        last = s
                        s.save(self.avd)
                        DispatchQueue.main.async { self.deviceView.setShape(s) }
                    }
                    if Date().timeIntervalSince(b) > 60 { return }
                }
                Thread.sleep(forTimeInterval: booted == nil ? 3 : 5)
            }
        }
    }

    /// Background queue: finds or boots the emulator, then hands the client to the main thread.
    private func connect() {
        var emu = RunningEmulator.find(avd: avd.id)
        if emu == nil {
            do { try launcher.launch(avd: avd.id, extra: launchArgs) } catch {
                status("Could not start the emulator: \(error.localizedDescription)", busy: false)
                return
            }
            let deadline = Date().addingTimeInterval(90)
            while emu == nil && Date() < deadline && !closing {
                if !launcher.isRunning {
                    status("The emulator exited during startup", busy: false)
                    return
                }
                usleep(250_000)
                emu = RunningEmulator.find(avd: avd.id)
            }
        }
        if closing {
            // The window closed while we were booting: stop what we started (no-op otherwise).
            launcher.terminate()
            return
        }
        guard let emu else {
            status("The emulator did not come up", busy: false)
            return
        }
        guard let c = try? EmulatorClient(port: emu.grpcPort, token: emu.token), c.waitUntilReachable(timeout: 60) else {
            if !closing { status("Cannot reach the emulator over gRPC (port \(emu.grpcPort))", busy: false) }
            return
        }
        DispatchQueue.main.async {
            guard !self.closing else {
                DispatchQueue.global().async { c.close() }
                return
            }
            self.client = c
            self.deviceView.client = c
        let controls = ControlsModel.for(self.avd.id)
            controls.serial = emu.adbSerial
            self.adbSerial = emu.adbSerial
            controls.client = c
            self.pushPasteboard()
            c.streamClipboard { [weak self] text in
                DispatchQueue.main.async { self?.guestClipboard(text) }
            }
            self.streamFrames(c, pid: emu.pid)
            if let port = emu.serialPort { self.fetchScreenShape(serialPort: port) }
        }
    }

    private func streamFrames(_ c: EmulatorClient, pid: Int32) {
        c.startFrames(width: avd.width, height: avd.height, onFrame: { [weak self] f in
            self?.enqueue(f)
        }, onEnd: { [weak self, weak c] _ in
            // `c` is weak: a strong one here would keep the client alive from its own stream.
            guard let self, let c, !self.closing else { return }
            if kill(pid, 0) != 0 {
                self.status("The emulator has stopped", busy: false)
                return
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { self.streamFrames(c, pid: pid) }
        })
    }

    private func enqueue(_ f: Frame) {
        frameLock.lock()
        pendingFrame = f
        let schedule = !frameScheduled
        frameScheduled = true
        frameLock.unlock()
        guard schedule else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.frameLock.lock()
            let f = self.pendingFrame
            self.pendingFrame = nil
            self.frameScheduled = false
            self.frameLock.unlock()
            if let f { self.deviceView.show(f); self.lastSurface = f.surface }
        }
    }

    private func status(_ text: String, busy: Bool) {
        DispatchQueue.main.async { self.deviceView.showStatus(text, busy: busy) }
    }

    /// Main thread: detaches from the emulator and returns the blocking rest (closing gRPC,
    /// stopping the emulator) to run off the main thread. The emulator is stopped only if
    /// this app started it; one that was already running (Android Studio, terminal) is left alone.
    func shutdown() -> () -> Void {
        closingLock.withLock { _closing = true }
        let c = client
        client = nil
        deviceView.client = nil
        ControlsModel.for(avd.id).client = nil
        return { [launcher] in
            c?.close()
            launcher.terminate()
        }
    }

    /// Green button: toggle physical size / fit to screen instead of filling the screen.
    func windowShouldZoom(_ window: NSWindow, toFrame newFrame: NSRect) -> Bool {
        toggleSize()
        return false
    }

    func windowDidResize(_ notification: Notification) {
        updateToolbarStyle()
        if !root.compact { DispatchQueue.main.async { [weak self] in self?.checkToolbarOverflow() } }
        window?.invalidateShadow()
    }

    /// Simulator's two layouts: unified (title + subtitle left, buttons right) when wide,
    /// expanded (one-line "Name – OS" title, buttons centred below) when narrow.
    private func updateToolbarStyle() {
        guard let win = window, let tb = win.toolbar else { return }
        let compact = root.isCompact(width: win.frame.width)
        guard compact != root.compact || !root.styled else { return }
        root.styled = true
        root.compact = compact
        if compact {
            win.toolbarStyle = .expanded
            win.title = "\(avd.name) – \(avd.osLabel)"
            win.subtitle = ""
            // Centre the buttons on their own row.
            if tb.items.first?.itemIdentifier != .flexibleSpace {
                tb.insertItem(withItemIdentifier: .flexibleSpace, at: 0)
                tb.insertItem(withItemIdentifier: .flexibleSpace, at: tb.items.count)
            }
        } else {
            win.toolbarStyle = .unified
            win.title = avd.name
            win.subtitle = avd.osLabel
            // No spacer in the wide layout: a flexible space keeps the title from
            // shrinking (it then reserves ~160 pt) and the buttons overflow much sooner.
            for i in tb.items.indices.reversed() where tb.items[i].itemIdentifier == .flexibleSpace {
                tb.removeItem(at: i)
            }
        }
        // Round the bottom of the real titlebar into Simulator's plate.
        if let c = win.standardWindowButton(.closeButton)?.superview?.superview {
            c.wantsLayer = true
            c.layer?.cornerRadius = compact ? 16 : windowCornerRadius(win)
            c.layer?.cornerCurve = .continuous
            c.layer?.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
            c.layer?.masksToBounds = true
            fillTitlebarBackground(in: c)
        }
        root.needsLayout = true
    }

    /// The system's corner radius for this window (26 on macOS 26, 16 on macOS 27), so the
    /// plate's bottom corners match its top ones. Private, hence the fallback.
    private func windowCornerRadius(_ win: NSWindow) -> CGFloat {
        let key = "_cornerRadius"
        if win.responds(to: NSSelectorFromString(key)), let r = win.value(forKey: key) as? CGFloat, r > 0 { return r }
        return RootView.chromeHeight(compact: false) / 2
    }

    /// macOS 27 keeps the titlebar's background view (same place, same size) but no longer
    /// paints it for full-size-content windows, so the plate was see-through. Put the colour
    /// macOS 26 uses (sRGB 30) back inside that view; 26 still paints it and is left alone.
    private func fillTitlebarBackground(in container: NSView) {
        guard ProcessInfo.processInfo.isOperatingSystemAtLeast(OperatingSystemVersion(majorVersion: 27, minorVersion: 0, patchVersion: 0)),
              let bg = container.subviews.first(where: { String(describing: type(of: $0)) == "NSTitlebarBackgroundView" })
                ?? container.subviews.lazy.flatMap(\.subviews).first(where: { String(describing: type(of: $0)) == "NSTitlebarBackgroundView" }),
              bg.layer?.backgroundColor == nil,
              !bg.subviews.contains(where: { $0.identifier == Self.plateID }) else { return }
        let plate = NSView(frame: bg.bounds)
        plate.identifier = Self.plateID
        plate.autoresizingMask = [.width, .height]
        plate.wantsLayer = true
        plate.layer?.backgroundColor = CGColor(srgbRed: 30 / 255, green: 30 / 255, blue: 30 / 255, alpha: 1)
        bg.addSubview(plate)
    }

    private static let plateID = NSUserInterfaceItemIdentifier("DroidViewTitlebarPlate")

    /// Simulator never folds buttons into ">>": if the unified toolbar overflows, the
    /// window is too narrow for this title, so remember that width and go compact.
    private func checkToolbarOverflow() {
        guard let win = window, !root.compact,
              let bar = win.standardWindowButton(.closeButton)?.superview?.superview else { return }
        bar.layoutSubtreeIfNeeded()
        func clipped(_ v: NSView) -> Bool {
            if !v.isHidden, String(describing: type(of: v)).contains("ClippedItemsIndicator") { return true }
            return v.subviews.contains(where: clipped)
        }
        guard clipped(bar) else { return }
        root.compactWidth = win.frame.width + 2
        updateToolbarStyle()
        if !win.inLiveResize { applyScale(keepTopCenter: true) }
    }

    func windowDidEndLiveResize(_ notification: Notification) {
        // The plate height may have changed mid-drag; settle the window to the right size.
        applyScale(keepTopCenter: true)
    }

    /// Set by the app: forget this window (and stop the emulator it started).
    var onClose: ((DeviceWindowController) -> Void)?

    func windowWillClose(_ notification: Notification) {
        onClose?(self)
    }

    func windowDidBecomeKey(_ notification: Notification) {
        AppState.shared.keyDevice = self
        window?.makeFirstResponder(deviceView)
        pushPasteboard()
    }

    func windowDidResignKey(_ notification: Notification) {
        if AppState.shared.keyDevice === self { AppState.shared.keyDevice = nil }
        deviceView.releaseHeldKeys()
    }

    // MARK: - Clipboard sync

    /// Host → guest when the host clipboard changed since we last looked.
    func pushPasteboard() {
        let pb = NSPasteboard.general
        guard pb.changeCount != lastPasteboardCount else { return }
        lastPasteboardCount = pb.changeCount
        if let s = pb.string(forType: .string), s != lastGuestClip { client?.setClipboard(s) }
    }

    /// Guest → host.
    private func guestClipboard(_ text: String) {
        guard !text.isEmpty, text != lastGuestClip else { return }
        lastGuestClip = text
        let pb = NSPasteboard.general
        if pb.string(forType: .string) == text { return }
        pb.clearContents()
        pb.setString(text, forType: .string)
        lastPasteboardCount = pb.changeCount
    }

    // MARK: - Actions

    @objc func home() { client?.key(named: "GoHome") }
    @objc func back() { client?.key(named: "GoBack") }
    @objc func appSwitch() { client?.key(named: "AppSwitch") }
    @objc func power() { client?.key(named: "Power") }
    @objc func volumeUp() { client?.key(named: "AudioVolumeUp") }
    @objc func volumeDown() { client?.key(named: "AudioVolumeDown") }
    @objc func rotateLeft() { rotate(by: 90) }
    @objc func rotateRight() { rotate(by: -90) }
    @objc func physicalSize() { setScale(1) }
    @objc func fitScreen() { setScale(computeFitScale()) }

    /// Toolbar button: opens the SwiftUI Extended Controls scene for this device.
    @objc func showControls() {
        AppState.shared.openControls?(avd.id)
    }

    func rotate(by deg: Double) {
        rotationDegrees = (rotationDegrees + deg).truncatingRemainder(dividingBy: 360)
        client?.setRotation(degrees: rotationDegrees)
    }

    @objc func screenshot() {
        guard let c = client else { return }
        deviceView.flashScreen()
        NSSound(named: "Grab")?.play()
        let name = avd.name
        let serial = adbSerial
        DispatchQueue.global(qos: .userInitiated).async {
            // adb's screencap leaves out SystemUI's painted corners and cutout; the emulator's
            // own screenshot is the displayed frame with them, so it is only the fallback.
            if let serial, let png = ADB.screencapPNG(serial) {
                Self.saveScreenshot(png, name: name)
            } else {
                c.screenshotPNG().whenSuccess { Self.saveScreenshot($0, name: name) }
            }
        }
    }

    private static func saveScreenshot(_ data: Data, name: String) {
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let desktop = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask)[0]
        let url = desktop.appendingPathComponent("\(name) \(fmt.string(from: Date())).png")
        try? data.write(to: url)
    }
}
