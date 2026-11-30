import AppKit

// MARK: - Model

/// One AVD as the device list shows it: static facts plus what is running right now.
struct DeviceRow: Identifiable {
    var id: String { avd.id }
    enum State { case shutDown, booting, booted }

    let avd: AVDInfo
    var emulator: RunningEmulator?
    var state: State
    var diskBytes: Int64?

    var statusText: String {
        switch state {
        case .shutDown: return "Shut Down"
        case .booting: return "Booting…"
        case .booted: return "Booted"
        }
    }

    var osText: String { avd.api.map { "\(avd.osLabel) (API \($0))" } ?? avd.osLabel }
    var imageText: String { [avd.variant, avd.abi].filter { !$0.isEmpty }.joined(separator: " · ") }
    var screenText: String { "\(avd.width) × \(avd.height) · \(avd.density) dpi" }
}

enum DeviceCatalog {
    private static var diskCache: [String: (bytes: Int64, at: Date)] = [:]
    /// Emulator processes known to have finished booting: adb is only asked while booting.
    private static var bootedPIDs: Set<Int32> = []
    private static let lock = NSLock()

    /// Reads every AVD and asks adb whether the running ones finished booting.
    /// Blocking (adb), so call it off the main thread. `includeDisk` walks the AVD folders
    /// (cached for 30 s); only the Devices window shows the result.
    static func snapshot(includeDisk: Bool = true) -> [DeviceRow] {
        let running = RunningEmulator.all()
        lock.withLock { bootedPIDs.formIntersection(running.map(\.pid)) }
        return AVDInfo.all().map { id in
            let avd = AVDInfo.load(id: id)
            let emu = running.first { $0.avdID == id }
            let state: DeviceRow.State = emu.map { isBooted($0) ? .booted : .booting } ?? .shutDown
            return DeviceRow(avd: avd, emulator: emu, state: state, diskBytes: includeDisk ? diskUsage(avd) : nil)
        }
    }

    private static func isBooted(_ emu: RunningEmulator) -> Bool {
        if lock.withLock({ bootedPIDs.contains(emu.pid) }) { return true }
        guard emu.bootCompleted else { return false }
        lock.withLock { _ = bootedPIDs.insert(emu.pid) }
        return true
    }

    /// Space the AVD really takes (qcow2 overlays and snapshots are sparse), refreshed every 30 s.
    private static func diskUsage(_ avd: AVDInfo) -> Int64? {
        if let c = lock.withLock({ diskCache[avd.id] }), -c.at.timeIntervalSinceNow < 30 { return c.bytes }
        let keys: [URLResourceKey] = [.totalFileAllocatedSizeKey, .isRegularFileKey]
        guard let e = FileManager.default.enumerator(at: avd.directory, includingPropertiesForKeys: keys) else { return nil }
        var total: Int64 = 0
        for case let url as URL in e {
            guard let v = try? url.resourceValues(forKeys: Set(keys)), v.isRegularFile == true else { continue }
            total += Int64(v.totalFileAllocatedSize ?? 0)
        }
        lock.withLock { diskCache[avd.id] = (total, Date()) }
        return total
    }
}
