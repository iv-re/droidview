import AppKit
import SwiftUI

/// droidview [--avd NAME] [--list] [--snap out.png] [--rotate DEGREES]
struct Options {
    var avd: String?
    var list = false
    var snap: String?
    var rotate: Double?

    init(_ args: [String]) {
        var it = args.dropFirst().makeIterator()
        while let a = it.next() {
            switch a {
            case "--avd": avd = it.next()
            case "--list": list = true
            case "--snap": snap = it.next()
            case "--rotate": rotate = Double(it.next() ?? "")
            default:
                // macOS passes -psn_… or -NSDocumentRevisionsDebugMode when launched from Finder/Xcode.
                if !a.hasPrefix("-") { avd = a }
            }
        }
    }
}

let opts = Options(CommandLine.arguments)

if opts.list {
    for r in DeviceCatalog.snapshot() {
        let live = r.emulator.map { e in
            ", pid \(e.pid), gRPC \(e.grpcPort)" + (e.adbSerial.map { ", \($0)" } ?? "")
        } ?? ""
        print([r.avd.id, r.avd.name, r.osText, r.imageText, r.screenText,
               r.diskBytes.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "—",
               r.statusText + live].joined(separator: "\t"))
    }
    exit(0)
}

/// Debug: turn the running device (degrees around the screen normal) and exit.
if let deg = opts.rotate {
    guard let emu = RunningEmulator.find(avd: opts.avd) else { print("no running emulator"); exit(1) }
    let c = try EmulatorClient(port: emu.grpcPort, token: emu.token)
    _ = c.waitUntilReachable(timeout: 10)
    c.setRotation(degrees: deg)
    Thread.sleep(forTimeInterval: 0.5)
    c.close()
    exit(0)
}

/// Headless check: grab one streamed frame through the same path the window uses.
if let out = opts.snap {
    guard let emu = RunningEmulator.find(avd: opts.avd) else { print("no running emulator"); exit(1) }
    let avd = AVDInfo.load(id: emu.avdID)
    let c = try EmulatorClient(port: emu.grpcPort, token: emu.token)
    guard c.waitUntilReachable(timeout: 10) else { print("gRPC unreachable"); exit(1) }
    let sem = DispatchSemaphore(value: 0)
    var got: Frame?
    var n = 0
    let t0 = Date()
    c.startFrames(width: avd.width, height: avd.height, onFrame: { f in
        n += 1
        if got == nil { got = f; sem.signal() }
    }, onEnd: { e in print("stream ended: \(String(describing: e))"); sem.signal() })
    _ = sem.wait(timeout: .now() + 10)
    guard let f = got else { print("no frame"); exit(1) }
    Thread.sleep(forTimeInterval: 2)
    print("frame \(f.surface.width)x\(f.surface.height) rotation \(f.rotation) first after \(String(format: "%.2f", -t0.timeIntervalSinceNow - 2))s, \(n) frames in ~2s")
    let rep = NSBitmapImageRep(cgImage: f.surface.makeImage()!)
    try rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
    c.close()
    exit(0)
}

/// Which device window is key — drives the Device menu (disabled for other windows).
@Observable
final class AppState {
    static let shared = AppState()
    var keyDevice: DeviceWindowController?
    /// Opens the Extended Controls scene for an AVD id; set by the Device menu's command.
    @ObservationIgnored var openControls: ((String) -> Void)?
    /// Opens the Devices window; set by Window ▸ Devices.
    @ObservationIgnored var openDevices: (() -> Void)?
}

/// AppKit side of the app: the device windows (custom-drawn, one per AVD, like Simulator),
/// the Dock menu and emulator shutdown. The Devices window and the menus are SwiftUI.
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var controllers: [String: DeviceWindowController] = [:]
    /// Emulators of closed windows still being stopped (quick-boot snapshot save);
    /// quitting waits for them.
    private let stopping = DispatchGroup()

    func applicationDidFinishLaunching(_ n: Notification) {
        let model = DevicesModel.shared
        model.open = { [weak self] id, args in self?.openDevice(id, launchArgs: args) }
        model.closeWindow = { [weak self] id in self?.controllers[id]?.window?.close() }
        model.screenImage = { [weak self] id in self?.controllers[id]?.lastScreen }
        model.start()

        let id = opts.avd ?? RunningEmulator.find(avd: nil)?.avdID ?? AVDInfo.all().first
        if let id { openDevice(id) } else { showDevices() }
        NSApp.activate()
    }

    /// Brings the device's window forward, or opens one (booting the AVD if needed).
    func openDevice(_ id: String, launchArgs: [String] = []) {
        if let c = controllers[id] {
            c.window?.makeKeyAndOrderFront(nil)
            return
        }
        let c = DeviceWindowController(avd: AVDInfo.load(id: id), launchArgs: launchArgs)
        c.onClose = { [weak self] c in self?.deviceWindowClosed(c) }
        if let front = controllers.values.compactMap(\.window).first(where: \.isVisible), let win = c.window {
            place(win, nextTo: front)
        }
        controllers[id] = c
        c.showWindow(nil)
        c.window?.makeKeyAndOrderFront(nil)
        c.start()
        DevicesModel.shared.refresh()
    }

    /// To the right of the front device window if it fits on screen, otherwise cascaded.
    private func place(_ win: NSWindow, nextTo front: NSWindow) {
        let vis = (front.screen ?? NSScreen.main)?.visibleFrame ?? .zero
        let x = front.frame.maxX + 20
        if x + win.frame.width <= vis.maxX {
            win.setFrameTopLeftPoint(NSPoint(x: x, y: front.frame.maxY))
        } else {
            win.setFrameTopLeftPoint(NSPoint(x: front.frame.minX + 28, y: front.frame.maxY - 28))
        }
    }

    private func deviceWindowClosed(_ c: DeviceWindowController) {
        controllers[c.avd.id] = nil
        if AppState.shared.keyDevice === c { AppState.shared.keyDevice = nil }
        let stop = c.shutdown()
        DispatchQueue.global(qos: .userInitiated).async(group: stopping) {
            stop()
            DispatchQueue.main.async { DevicesModel.shared.refresh() }
        }
    }

    /// Opens the SwiftUI Devices window from AppKit (Dock, launch without AVDs).
    @objc func showDevices() {
        NSApp.activate()
        AppState.shared.openDevices?()
    }

    /// Dock icon clicked with no window open (the app keeps running without one).
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !hasVisibleWindows { showDevices() }
        return false
    }

    /// Dock menu: the system lists our windows above; add the File ▸ Device list
    /// (every AVD by Android version, running ones checked) and the Devices window.
    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let model = DevicesModel.shared
        let sub = NSMenu(title: "Device")
        if model.rows.isEmpty {
            sub.addItem(withTitle: model.emptyListTitle, action: nil, keyEquivalent: "").isEnabled = false
        }
        for (os, rows) in model.byOS {
            if sub.numberOfItems > 0 { sub.addItem(.separator()) }
            sub.addItem(.sectionHeader(title: os))
            for r in rows {
                let i = sub.addItem(withTitle: r.avd.name, action: #selector(openFromDock(_:)), keyEquivalent: "")
                i.target = self
                i.representedObject = r.id
                i.state = r.state != .shutDown ? .on : .off
            }
        }
        let m = NSMenu()
        m.addItem(withTitle: "Device", action: nil, keyEquivalent: "").submenu = sub
        m.addItem(withTitle: DevicesScene.title, action: #selector(showDevices), keyEquivalent: "").target = self
        return m
    }

    @objc private func openFromDock(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? String { openDevice(id) }
    }

    func applicationWillTerminate(_ n: Notification) {
        // Every emulator saves its snapshot at the same time, not one after another.
        let stops = controllers.values.map { $0.shutdown() }
        DispatchQueue.concurrentPerform(iterations: stops.count) { stops[$0]() }
        _ = stopping.wait(timeout: .now() + 20)
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ s: NSApplication) -> Bool { false }
    func applicationDidBecomeActive(_ n: Notification) {
        AppState.shared.keyDevice?.pushPasteboard()
    }
}

DroidViewApp.main()
