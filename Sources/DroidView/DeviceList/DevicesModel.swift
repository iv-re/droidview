import Foundation
import Observation

@Observable
final class DevicesModel {
    static let shared = DevicesModel()
    var rows: [DeviceRow] = []
    var loaded = false
    var emulatorInstalled = true
    var selection: String?
    var filter = ""
    /// A destructive action waiting for the user's OK. Kept here, not in the view that asks,
    /// because that view may be a context menu's content, which is gone once the menu closes.
    var pendingConfirm: PendingConfirm?

    /// Opens (and if needed boots) a device window, with extra emulator flags.
    @ObservationIgnored var open: (String, [String]) -> Void = { _, _ in }
    /// Closes our window on that device, if there is one.
    @ObservationIgnored var closeWindow: (String) -> Void = { _ in }
    /// Latest frame from our window on that device, if one is open.
    @ObservationIgnored var screenImage: (String) -> ScreenFrame? = { _ in nil }
    /// Screen thumbnails of running devices, refreshed with the list.
    var screens: [String: ScreenFrame] = [:]

    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var refreshing = false
    /// Whether the Devices window is open. Without it the list still refreshes (the
    /// File menu uses it) but skips disk usage and screen thumbnails.
    @ObservationIgnored var windowVisible = false {
        didSet { if windowVisible && !oldValue { refresh() } }
    }

    var selected: DeviceRow? { rows.first { $0.id == selection } }

    /// File ▸ Device and the Dock menu: rows by Android version (newest first), names sorted.
    var byOS: [(os: String, rows: [DeviceRow])] {
        Dictionary(grouping: rows, by: \.avd.osLabel)
            .map { (os: $0.key, rows: $0.value.sorted { $0.avd.name < $1.avd.name }) }
            .sorted { (Double($0.rows[0].avd.api ?? "") ?? 0) > (Double($1.rows[0].avd.api ?? "") ?? 0) }
    }

    /// What the device menus show when there is nothing to list.
    var emptyListTitle: String { emulatorInstalled ? "No Virtual Devices" : "Android Emulator Not Found" }

    func start() {
        refresh()
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.refresh() }
    }

    func refresh() {
        guard !refreshing else { return }
        refreshing = true
        let detailed = windowVisible
        DispatchQueue.global(qos: .userInitiated).async {
            let fresh = DeviceCatalog.snapshot(includeDisk: detailed)
            let installed = SDK.emulatorInstalled
            DispatchQueue.main.async {
                self.refreshing = false
                self.emulatorInstalled = installed
                self.rows = fresh
                self.loaded = true
                var screens: [String: ScreenFrame] = [:]
                if self.windowVisible {
                    for r in fresh where r.state != .shutDown { screens[r.id] = self.screenImage(r.id) }
                }
                self.screens = screens
                if self.selected == nil { self.selection = fresh.first?.id }
            }
        }
    }

    func shutDown(_ r: DeviceRow) {
        guard let emu = r.emulator else { return }
        closeWindow(r.id)
        if let i = rows.firstIndex(where: { $0.id == r.id }) {
            rows[i].state = .shutDown
            rows[i].emulator = nil
        }
        DispatchQueue.global().async { emu.shutDown() }
    }

    /// Moves the AVD (folder and its .ini) to the Trash — recoverable, unlike Studio's delete.
    func moveToTrash(_ r: DeviceRow) {
        closeWindow(r.id)
        let fm = FileManager.default
        try? fm.trashItem(at: r.avd.directory, resultingItemURL: nil)
        try? fm.trashItem(at: SDK.avdHome.appendingPathComponent("\(r.id).ini"), resultingItemURL: nil)
        rows.removeAll { $0.id == r.id }
        selection = rows.first?.id
        refresh()
    }
}

enum PendingConfirm {
    case wipe(DeviceRow)
    case trash(DeviceRow)

    var row: DeviceRow {
        switch self { case .wipe(let r), .trash(let r): r }
    }
}
