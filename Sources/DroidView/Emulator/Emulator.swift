import Foundation
import AppKit

/// Where the Android SDK lives and how a running emulator advertises itself.
enum SDK {
    static var root: URL {
        let env = ProcessInfo.processInfo.environment
        for key in ["ANDROID_HOME", "ANDROID_SDK_ROOT"] {
            if let p = env[key], !p.isEmpty { return URL(fileURLWithPath: p) }
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Android/sdk")
    }

    static var emulatorBinary: URL { root.appendingPathComponent("emulator/emulator") }

    /// False when there is no SDK where we look, or it lacks the Emulator package.
    static var emulatorInstalled: Bool { FileManager.default.isExecutableFile(atPath: emulatorBinary.path) }

    static var avdHome: URL {
        if let p = ProcessInfo.processInfo.environment["ANDROID_AVD_HOME"], !p.isEmpty {
            return URL(fileURLWithPath: p)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".android/avd")
    }

    /// Emulator 36.1 on macOS 27 crashes when it writes frames into shared memory;
    /// there frames come inline in the gRPC messages.
    static let sharedMemoryFramesBroken = ProcessInfo.processInfo.isOperatingSystemAtLeast(
        OperatingSystemVersion(majorVersion: 27, minorVersion: 0, patchVersion: 0))

    /// Each running emulator writes `pid_<pid>.ini` here with its gRPC port and token.
    static var runningDir: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches/TemporaryItems/avd/running")
    }
}

/// Parses `key=value` files (AVD config.ini, running pid_*.ini, build.prop).
func readIni(_ url: URL) -> [String: String] {
    guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [:] }
    var out: [String: String] = [:]
    for line in text.split(whereSeparator: \.isNewline) {
        let s = line.trimmingCharacters(in: .whitespaces)
        if s.isEmpty || s.hasPrefix("#") { continue }
        guard let eq = s.firstIndex(of: "=") else { continue }
        let k = s[..<eq].trimmingCharacters(in: .whitespaces)
        let v = s[s.index(after: eq)...].trimmingCharacters(in: .whitespaces)
        out[k] = v
    }
    return out
}

/// Static facts about an AVD, read from its config.ini and system image.
struct AVDInfo {
    let id: String              // Pixel_9_API_35
    let name: String            // Pixel 9
    let osLabel: String         // Android 15
    let width: Int              // natural (portrait) panel size in pixels
    let height: Int
    let density: Int
    let cornerRadiusPx: Double  // screen corner radius in panel pixels
    let api: String?            // "35"
    let variant: String         // "Google Play", "Google APIs", …
    let abi: String             // "x86_64"
    var directory: URL { SDK.avdHome.appendingPathComponent("\(id).avd") }

    /// Size in points at "physical" scale (1 dp = 1 pt).
    var dpSize: CGSize {
        let k = 160.0 / Double(max(density, 1))
        return CGSize(width: Double(width) * k, height: Double(height) * k)
    }

    static func load(id: String) -> AVDInfo {
        let dir = SDK.avdHome.appendingPathComponent("\(id).avd")
        let cfg = readIni(dir.appendingPathComponent("config.ini"))
        let w = Int(cfg["hw.lcd.width"] ?? "") ?? 1080
        let h = Int(cfg["hw.lcd.height"] ?? "") ?? 2400
        let d = Int(cfg["hw.lcd.density"] ?? "") ?? 420

        var display = cfg["avd.ini.displayname"] ?? id.replacingOccurrences(of: "_", with: " ")
        if let r = display.range(of: #"\s+API\s+[\d.]+$"#, options: .regularExpression) {
            display.removeSubrange(r)
        }

        var os = "Android"
        var api: String?
        if let sysdir = cfg["image.sysdir.1"], let m = sysdir.range(of: #"android-([\w.]+)"#, options: .regularExpression) {
            api = String(sysdir[m].dropFirst("android-".count))
        }
        let variant = cfg["tag.displaynames"] ?? cfg["tag.display"] ?? cfg["tag.id"].map {
            $0.split(separator: "_").map { $0.capitalized }.joined(separator: " ")
        } ?? ""
        if let sysdir = cfg["image.sysdir.1"] {
            let prop = readIni(SDK.root.appendingPathComponent(sysdir).appendingPathComponent("build.prop"))
            if let rel = prop["ro.build.version.release"] ?? prop["ro.system.build.version.release"] {
                os = "Android \(rel)"
            } else if let m = sysdir.range(of: #"android-(\d+)"#, options: .regularExpression) {
                os = "API " + sysdir[m].dropFirst("android-".count)
            }
        }

        let radius = cfg["skin.path"].flatMap(skinCornerRadius) ?? Double(min(w, h)) * 0.08
        return AVDInfo(id: id, name: display, osLabel: os, width: w, height: h, density: d, cornerRadiusPx: radius,
                       api: api, variant: variant, abi: cfg["abi.type"] ?? "")
    }

    private static var maskRadiusCache: [String: Double?] = [:]
    private static let maskLock = NSLock()

    /// Screen corner radius from the skin: its layout's `corner_radius`, or else measured
    /// on its mask image (the transparent screen hole). nil if the skin has neither.
    static func skinCornerRadius(_ skin: String) -> Double? {
        let layout = (try? String(contentsOfFile: skin + "/layout", encoding: .utf8)) ?? ""
        if let m = layout.range(of: #"corner_radius\s+(\d+)"#, options: .regularExpression),
           let v = Double(layout[m].split(separator: " ").last ?? "") {
            return v
        }
        guard let m = layout.range(of: #"mask\s+(\S+)"#, options: .regularExpression),
              let file = layout[m].split(separator: " ").last else { return nil }
        let path = skin + "/" + file
        maskLock.lock(); defer { maskLock.unlock() }
        if let cached = maskRadiusCache[path] { return cached }
        let r = measureMaskRadius(path)
        maskRadiusCache[path] = r
        return r
    }

    /// Walks the mask's diagonal from the screen hole's corner to where the hole begins;
    /// for a rounded corner that inset is r·(1 − 1/√2).
    private static func measureMaskRadius(_ path: String) -> Double? {
        guard let data = FileManager.default.contents(atPath: path),
              let rep = NSBitmapImageRep(data: data) else { return nil }
        let w = rep.pixelsWide, h = rep.pixelsHigh
        func alpha(_ x: Int, _ y: Int) -> CGFloat { rep.colorAt(x: x, y: y)?.alphaComponent ?? 0 }
        let hole = alpha(w / 2, h / 2)
        func inHole(_ x: Int, _ y: Int) -> Bool { abs(alpha(x, y) - hole) < 0.5 }
        var left = 0; while left < w / 2 && !inHole(left, h / 2) { left += 1 }
        var top = 0; while top < h / 2 && !inHole(w / 2, top) { top += 1 }
        guard left < w / 2, top < h / 2 else { return nil }
        var d = 0; while d < min(w, h) / 2 && !inHole(left + d, top + d) { d += 1 }
        return d == 0 ? nil : Double(d) / (1 - 1 / 2.0.squareRoot())
    }

    /// AVD ids sorted by most recently used first.
    static func all() -> [String] {
        let fm = FileManager.default
        let files = (try? fm.contentsOfDirectory(at: SDK.avdHome, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        return files
            .filter { $0.pathExtension == "avd" }
            .sorted {
                let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return a > b
            }
            .map { $0.deletingPathExtension().lastPathComponent }
    }
}

/// A live emulator process reachable over gRPC.
struct RunningEmulator {
    let pid: Int32
    let avdID: String
    let grpcPort: Int
    let token: String?
    /// Console port; adb knows the device as "emulator-<serialPort>".
    let serialPort: Int?

    static func find(avd: String?) -> RunningEmulator? {
        all().first { avd == nil || $0.avdID == avd }
    }

    /// Every live emulator that advertises itself (ours, Android Studio's, the terminal's).
    static func all() -> [RunningEmulator] {
        let files = (try? FileManager.default.contentsOfDirectory(at: SDK.runningDir, includingPropertiesForKeys: nil)) ?? []
        return files.compactMap { f in
            guard f.lastPathComponent.hasPrefix("pid_"), f.pathExtension == "ini",
                  let pid = Int32(f.deletingPathExtension().lastPathComponent.dropFirst(4)),
                  kill(pid, 0) == 0 else { return nil }
            let ini = readIni(f)
            guard let port = Int(ini["grpc.port"] ?? "") else { return nil }
            let id = ini["avd.id"] ?? URL(fileURLWithPath: ini["avd.dir"] ?? "").deletingPathExtension().lastPathComponent
            return RunningEmulator(pid: pid, avdID: id, grpcPort: port, token: ini["grpc.token"],
                                   serialPort: Int(ini["port.serial"] ?? ""))
        }
    }

    var adbSerial: String? { serialPort.map { "emulator-\($0)" } }

    /// True once Android has finished booting.
    var bootCompleted: Bool { adbSerial.map(ADB.bootCompleted) ?? false }

    /// Asks the emulator to quit through its console (works for any emulator, not only ours).
    func shutDown() {
        if let s = adbSerial, ADB.run(["-s", s, "emu", "kill"]) != nil { return }
        kill(pid, SIGTERM)
    }
}

enum ADB {
    /// Runs platform-tools adb and returns stdout, or nil if it failed or took longer than `timeout`.
    static func run(_ args: [String], timeout: TimeInterval = 5) -> String? {
        runData(args, timeout: timeout).map { String(decoding: $0, as: UTF8.self) }
    }

    /// Same as `run`, with stdout as raw bytes (for `exec-out screencap -p`).
    static func runData(_ args: [String], timeout: TimeInterval = 5) -> Data? {
        let p = Process()
        p.executableURL = SDK.root.appendingPathComponent("platform-tools/adb")
        p.arguments = args
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        let timer = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timer)
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        timer.cancel()
        guard p.terminationReason == .exit, p.terminationStatus == 0 else { return nil }
        return data
    }

    /// PNG of the device's screen as Android composes it for screenshots: without the
    /// rounded corners and cutout SystemUI paints over the display (those overlay windows
    /// are excluded from screenshots, unlike the emulator's own frames). nil on failure.
    static func screencapPNG(_ serial: String) -> Data? {
        guard let d = runData(["-s", serial, "exec-out", "screencap", "-p"], timeout: 10),
              d.starts(with: [0x89, 0x50, 0x4E, 0x47]) else { return nil }
        return d
    }

    /// sys.boot_completed of the device with that serial ("emulator-5554").
    static func bootCompleted(_ serial: String) -> Bool {
        run(["-s", serial, "shell", "getprop", "sys.boot_completed"])?
            .trimmingCharacters(in: .whitespacesAndNewlines) == "1"
    }
}

/// Starts an emulator without its own window: we draw the screen ourselves.
final class EmulatorLauncher {
    // Launched on the connect queue, terminated from the shutdown queue.
    private let lock = NSLock()
    private var _process: Process?
    private var process: Process? { lock.withLock { _process } }

    func launch(avd: String, extra: [String] = []) throws {
        let p = Process()
        p.executableURL = SDK.emulatorBinary
        // Same flags Android Studio uses for its embedded view: the Qt window stays hidden,
        // gRPC needs the token from the pid_*.ini, and the emulator exits by itself
        // if nobody talks to it for 5 minutes (covers a crash of this app).
        p.arguments = ["-avd", avd, "-qt-hide-window", "-grpc-use-token", "-idle-grpc-timeout", "300"] + extra
        let log = FileManager.default.temporaryDirectory.appendingPathComponent("droidview-\(avd).log")
        FileManager.default.createFile(atPath: log.path, contents: nil)
        let h = try FileHandle(forWritingTo: log)
        p.standardOutput = h
        p.standardError = h
        try p.run()
        lock.withLock { _process = p }
    }

    /// The emulator saves its quick-boot snapshot on SIGTERM, so the next start is fast.
    func terminate() {
        guard let p = process, p.isRunning else { return }
        p.terminate()
        let deadline = Date().addingTimeInterval(15)
        while p.isRunning && Date() < deadline { usleep(100_000) }
    }

    var isRunning: Bool { process?.isRunning ?? false }
}
