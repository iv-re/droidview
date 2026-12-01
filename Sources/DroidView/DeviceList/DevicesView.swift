import AppKit
import SwiftUI
import Observation

struct DevicesView: View {
    @Bindable var model: DevicesModel

    private var visible: [DeviceRow] {
        let q = model.filter.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return model.rows }
        return model.rows.filter {
            $0.avd.name.localizedCaseInsensitiveContains(q) || $0.osText.localizedCaseInsensitiveContains(q)
                || $0.id.localizedCaseInsensitiveContains(q)
        }
    }

    var body: some View {
        NavigationSplitView {
            sidebar
                .navigationSplitViewColumnWidth(min: 200, ideal: 240, max: 320)
        } detail: {
            if let r = model.selected {
                DeviceDetail(row: r, model: model).id(r.id)
            } else if model.loaded && model.rows.isEmpty && !model.emulatorInstalled {
                ContentUnavailableView("Android Emulator Not Found", systemImage: "exclamationmark.triangle",
                                       description: Text("""
                                           DroidView looks for the Android SDK in \((SDK.root.path as NSString).abbreviatingWithTildeInPath). \
                                           Install the Android Emulator with Android Studio’s SDK Manager.
                                           """))
            } else if model.loaded && model.rows.isEmpty {
                ContentUnavailableView("No Virtual Devices", systemImage: "smartphone",
                                       description: Text("Create one in Android Studio’s Device Manager."))
            } else {
                ContentUnavailableView("No Selection", systemImage: "smartphone")
            }
        }
        .navigationTitle("Devices")
        .modifier(DeviceConfirmations(model: model))
        .onAppear { model.windowVisible = true }
        .onDisappear { model.windowVisible = false }
    }

    private var sidebar: some View {
        let running = visible.filter { $0.state != .shutDown }
        let off = visible.filter { $0.state == .shutDown }
        return List(selection: $model.selection) {
            if !running.isEmpty {
                Section("Running") { ForEach(running) { row($0) } }
            }
            if !off.isEmpty {
                Section("Shut Down") { ForEach(off) { row($0) } }
            }
        }
        .searchable(text: $model.filter, placement: .sidebar, prompt: "Filter")
    }

    private func row(_ r: DeviceRow) -> some View {
        Label {
            VStack(alignment: .leading, spacing: 1) {
                Text(r.avd.name)
                Text(r.osText).font(.caption).foregroundStyle(.secondary)
            }
        } icon: {
            Image(systemName: "smartphone")
        }
        .tag(r.id)
        .contextMenu { DeviceActions(row: r, model: model, inMenu: true) }
    }
}

/// The Wipe and Trash confirmations, shown by the window whichever menu or toolbar asked.
private struct DeviceConfirmations: ViewModifier {
    @Bindable var model: DevicesModel

    private func isPresented(_ match: @escaping (PendingConfirm) -> Bool) -> Binding<Bool> {
        Binding(get: { model.pendingConfirm.map(match) ?? false },
                set: { if !$0 { model.pendingConfirm = nil } })
    }

    func body(content: Content) -> some View {
        let row = model.pendingConfirm?.row
        content
            .confirmationDialog("Wipe all data on “\(row?.avd.name ?? "")”?",
                                isPresented: isPresented { if case .wipe = $0 { true } else { false } },
                                presenting: row) { r in
                Button("Wipe Data and Boot", role: .destructive) { model.open(r.id, ["-wipe-data"]) }
            } message: { _ in
                Text("Apps, accounts and settings are erased and the device boots as new. This can’t be undone.")
            }
            .confirmationDialog("Move “\(row?.avd.name ?? "")” to the Trash?",
                                isPresented: isPresented { if case .trash = $0 { true } else { false } },
                                presenting: row) { r in
                Button("Move to Trash", role: .destructive) { model.moveToTrash(r) }
            } message: { _ in
                Text("The virtual device and its data are moved to the Trash.")
            }
    }
}

/// Open / Shut Down / Cold Boot / Wipe / Finder / Trash — shared by the toolbar and context menus.
struct DeviceActions: View {
    let row: DeviceRow
    let model: DevicesModel
    var inMenu = false

    var body: some View {
        let on = row.state != .shutDown
        Group {
            if inMenu {
                Button(on ? "Show Window" : "Open") { model.open(row.id, []) }
                if on { Button("Shut Down") { model.shutDown(row) } }
                Divider()
                more
            } else {
                if on {
                    Button { model.shutDown(row) } label: { Label("Shut Down", systemImage: "stop.fill") }
                        .help("Shut down \(row.avd.name)")
                }
                Button { model.open(row.id, []) } label: {
                    Label(on ? "Show Window" : "Open", systemImage: on ? "macwindow" : "play.fill")
                }
                .help(on ? "Bring \(row.avd.name)’s window forward" : "Boot \(row.avd.name) and open its window")
                Menu { more } label: { Label("More", systemImage: "ellipsis.circle") }
                    .help("More actions")
            }
        }
    }

    @ViewBuilder private var more: some View {
        let off = row.state == .shutDown
        Button("Cold Boot") { model.open(row.id, ["-no-snapshot-load"]) }.disabled(!off)
        Button("Wipe Data…") { model.pendingConfirm = .wipe(row) }.disabled(!off)
        Divider()
        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([row.avd.directory]) }
        Button("Copy Identifier") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(row.id, forType: .string)
        }
        Divider()
        Button("Move to Trash…") { model.pendingConfirm = .trash(row) }.disabled(!off)
    }
}

struct DeviceDetail: View {
    let row: DeviceRow
    let model: DevicesModel
    @State private var config: AVDConfig

    init(row: DeviceRow, model: DevicesModel) {
        self.row = row
        self.model = model
        _config = State(initialValue: AVDConfig(row.avd))
    }

    private var running: Bool { row.state != .shutDown }

    var body: some View {
        Form {
            Section {
                if running {
                    Label("Shut down \(row.avd.name) to change its settings. They apply on the next boot.",
                          systemImage: "info.circle")
                        .foregroundStyle(.secondary)
                }
                TextField("Name", text: str("avd.ini.displayname", row.avd.name)).disabled(running)
            } header: {
                header.padding(.bottom, 8)
            }

            Section("Startup") {
                picker("Orientation", "hw.initialOrientation", "portrait",
                       [("portrait", "Portrait"), ("landscape", "Landscape")])
                Picker("Default boot", selection: bootBinding) {
                    Text("Quick Boot").tag(true)
                    Text("Cold Boot").tag(false)
                }
                .disabled(running)
            }

            Section("Performance") {
                let cores = min(ProcessInfo.processInfo.activeProcessorCount, 16)
                picker("CPU cores", "hw.cpu.ncore", "4", (1...cores).map { ("\($0)", "\($0)") })
                megabytes("Memory", "hw.ramSize", unit: "", def: 2048,
                          options: [1024, 2048, 3072, 4096, 6144, 8192, 12288, 16384])
                megabytes("VM heap", "vm.heapSize", unit: "M", def: 228, options: [128, 192, 228, 256, 384, 512])
                picker("Graphics", "hw.gpu.mode", "auto",
                       [("auto", "Automatic"), ("host", "Hardware"), ("swiftshader_indirect", "Software")])
            }

            Section {
                megabytes("Internal storage", "disk.dataPartition.size", unit: "G", def: 6 * 1024,
                          options: [2, 4, 6, 8, 16, 32, 64].map { $0 * 1024 })
            } header: {
                Text("Storage")
            } footer: {
                Text("Making storage larger keeps your data; making it smaller needs Wipe Data.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("Camera") {
                picker("Front", "hw.camera.front", "none",
                       [("none", "None"), ("emulated", "Emulated"), ("webcam0", "Mac Camera")])
                picker("Rear", "hw.camera.back", "emulated",
                       [("none", "None"), ("emulated", "Emulated"), ("virtualscene", "Virtual Scene"), ("webcam0", "Mac Camera")])
            }

            Section("Network") {
                picker("Speed", "runtime.network.speed", "full",
                       [("full", "Full"), ("lte", "LTE"), ("hsdpa", "HSDPA"), ("umts", "UMTS"),
                        ("edge", "EDGE"), ("gprs", "GPRS"), ("gsm", "GSM")])
                picker("Latency", "runtime.network.latency", "none",
                       [("none", "None"), ("umts", "UMTS"), ("edge", "EDGE"), ("gprs", "GPRS")])
            }

            Section("Input") {
                Toggle("Hardware keyboard", isOn: Binding(
                    get: { config["hw.keyboard"] != "no" },
                    set: { config.set("hw.keyboard", $0 ? "yes" : "no") }))
                    .disabled(running)
            }
        }
        .formStyle(.grouped)
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) { DeviceActions(row: row, model: model) }
        }
    }

    // MARK: Header (Xcode Devices style: facts on the left, the phone on the right)

    private var header: some View {
        HStack(alignment: .top, spacing: 24) {
            VStack(alignment: .leading, spacing: 10) {
                Text(row.avd.name).font(.title).fontWeight(.semibold)
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
                    GridRow {
                        Text("Status").foregroundStyle(.secondary).gridColumnAlignment(.trailing)
                        StatusText(state: row.state, text: row.statusText)
                    }
                    fact("System", row.osText)
                    fact("Model", modelText)
                    fact("Services", row.avd.variant.isEmpty ? "—" : row.avd.variant)
                    fact("ABI", abiText)
                    fact("Screen", row.screenText)
                    fact("Disk", row.diskBytes.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "—")
                    fact("Identifier", row.id)
                    if let s = row.emulator?.adbSerial { fact("ADB", s) }
                }
                .font(.callout)
                .textSelection(.enabled)
            }
            Spacer(minLength: 0)
            PhonePreview(avd: row.avd, screen: model.screens[row.id])
                .frame(maxWidth: 280, maxHeight: 200, alignment: .topTrailing)
                .padding(.trailing, 4)
        }
        .foregroundStyle(.primary)
        .textCase(nil)
    }

    private var modelText: String {
        let maker = config["hw.device.manufacturer"] ?? ""
        // "pixel_9_pro" → "Pixel 9 Pro"
        let dev = (config["hw.device.name"] ?? "").split(separator: "_")
            .map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
        return [maker, dev].filter { !$0.isEmpty }.joined(separator: " ").ifEmpty("—")
    }

    private var abiText: String {
        let abis = config.imageABIs
        guard let native = abis.first else { return row.avd.abi.ifEmpty("—") }
        let translated = abis.dropFirst()
        return translated.isEmpty ? native : "\(native) (translates \(translated.joined(separator: ", ")))"
    }

    private func fact(_ k: String, _ v: String) -> some View {
        GridRow {
            Text(k).foregroundStyle(.secondary).gridColumnAlignment(.trailing)
            Text(v)
        }
    }

    // MARK: Bindings into config.ini

    private func str(_ key: String, _ def: String) -> Binding<String> {
        Binding(get: { config[key] ?? def }, set: { config.set(key, $0) })
    }

    private var bootBinding: Binding<Bool> {
        Binding(get: { config["fastboot.forceColdBoot"] != "yes" },
                set: {
                    config.set("fastboot.forceFastBoot", $0 ? "yes" : "no")
                    config.set("fastboot.forceColdBoot", $0 ? "no" : "yes")
                })
    }

    private func picker(_ title: String, _ key: String, _ def: String, _ options: [(String, String)]) -> some View {
        let cur = config[key] ?? def
        let all = options.contains { $0.0 == cur } ? options : options + [(cur, cur)]
        return Picker(title, selection: str(key, def)) {
            ForEach(all, id: \.0) { Text($0.1).tag($0.0) }
        }
        .disabled(running)
    }

    /// Size settings stored as "4096", "228M", "6G" or "512 MB"; shown as MB/GB.
    private func megabytes(_ title: String, _ key: String, unit: String, def: Int, options: [Int]) -> some View {
        let cur = Self.parseMB(config[key]) ?? def
        let all = Array(Set(options + [cur])).sorted()
        return Picker(title, selection: Binding(
            get: { cur },
            set: { mb in
                switch unit {
                case "G" where mb % 1024 == 0: config.set(key, "\(mb / 1024)G")
                case "G", "M": config.set(key, "\(mb)M")
                default: config.set(key, "\(mb)")
                }
            })) {
            ForEach(all, id: \.self) { mb in
                Text(mb >= 1024 && mb % 1024 == 0 ? "\(mb / 1024) GB" : "\(mb) MB").tag(mb)
            }
        }
        .disabled(running)
    }

    static func parseMB(_ s: String?) -> Int? {
        guard let s = s?.trimmingCharacters(in: .whitespaces).uppercased(), !s.isEmpty else { return nil }
        let digits = s.prefix { $0.isNumber || $0 == "." }
        guard let v = Double(digits) else { return nil }
        let unit = s.dropFirst(digits.count).trimmingCharacters(in: .whitespaces)
        switch unit.first {
        case "G": return Int(v * 1024)
        case "K": return Int(v / 1024)
        default: return Int(v)
        }
    }
}

/// Plain status text with a small coloured dot, the way Finder and Xcode show state.
struct StatusText: View {
    let state: DeviceRow.State
    let text: String

    var body: some View {
        let color: Color = switch state { case .booted: .green; case .booting: .orange; case .shutDown: .secondary }
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(text)
        }
    }
}

private extension String {
    func ifEmpty(_ s: String) -> String { isEmpty ? s : self }
}
