import SwiftUI

enum ControlsPane: String, CaseIterable, Identifiable {
    case battery = "Battery", cellular = "Cellular", phone = "Phone", camera = "Camera",
         sensors = "Sensors", fingerprint = "Fingerprint"

    var id: Self { self }

    var symbol: String {
        switch self {
        case .battery: "battery.75percent"
        case .cellular: "antenna.radiowaves.left.and.right"
        case .phone: "phone"
        case .camera: "camera"
        case .sensors: "thermometer.medium"
        case .fingerprint: "touchid"
        }
    }
}

/// One Extended Controls window per device, keyed by AVD id. A SwiftUI scene like the
/// Devices window, so it gets the same toolbar and full-height sidebar.
struct ControlsScene: Scene {
    static let title = "Extended Controls"

    var body: some Scene {
        WindowGroup(Self.title, id: "controls", for: String.self) { $id in
            if let id { ControlsView(model: .for(id)) }
        }
        .defaultSize(width: 700, height: 480)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
    }
}

/// Device ▸ Extended Controls (⇧⌘E). The device window's toolbar button opens the same scene through `AppState.openControls`.
struct ControlsCommand: View {
    let avdID: String?
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        // SwiftUI builds this menu at launch: hand AppKit (the device window's toolbar
        // button) a direct way to open the scene, instead of going through the menu.
        let _ = register()
        // The key device is read when the item runs: the toolbar button can fire it before
        // SwiftUI has rebuilt the menu with the current `avdID`.
        Button(ControlsScene.title) {
            if let id = AppState.shared.keyDevice?.avd.id ?? avdID { openWindow(id: "controls", value: id) }
        }
            .keyboardShortcut("e", modifiers: [.command, .shift])
            .disabled(avdID == nil)
    }

    private func register() {
        let open = openWindow
        AppState.shared.openControls = { open(id: "controls", value: $0) }
    }
}

/// The emulator's Extended Controls as a regular Mac settings window: sections in a
/// sidebar, grouped forms on the right.
struct ControlsView: View {
    let model: ControlsModel
    @State private var pane: ControlsPane? = .battery
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationSplitView {
            List(ControlsPane.allCases, selection: $pane) { p in
                Label(p.rawValue, systemImage: p.symbol)
            }
            .navigationSplitViewColumnWidth(min: 170, ideal: 190, max: 240)
        } detail: {
            Group {
                if !model.connected {
                    ContentUnavailableView {
                        Label("Connecting to \(model.avd.name)…", systemImage: "smartphone")
                    } description: {
                        Text("The controls become available once the device is running.")
                    }
                } else {
                    switch pane ?? .battery {
                    case .battery: BatteryPane(model: model)
                    case .cellular: CellularPane(model: model)
                    case .phone: PhonePane(model: model)
                    case .camera: CameraPane(model: model)
                    case .sensors: SensorsPane(model: model)
                    case .fingerprint: FingerprintPane(model: model)
                    }
                }
            }
            .navigationTitle((pane ?? .battery).rawValue)
            .navigationSubtitle(model.avd.name)
        }
        // Closes with the device window (connected → disconnected), not while still connecting.
        .onChange(of: model.connected) { was, now in if was && !now { dismiss() } }
        .onAppear { model.load() }
    }
}

// MARK: - Battery

private struct BatteryPane: View {
    let model: ControlsModel

    var body: some View {
        Form {
            Section {
                LabeledContent("Charge level") {
                    HStack {
                        Slider(value: Binding(
                            get: { Double(model.battery.chargeLevel) },
                            set: {
                                let v = Int32($0.rounded())
                                guard v != model.battery.chargeLevel else { return }
                                model.battery.chargeLevel = v
                                model.pushBattery()
                            }), in: 0...100)
                        Text("\(model.battery.chargeLevel)%")
                            .monospacedDigit()
                            .frame(width: 44, alignment: .trailing)
                    }
                }
                Picker("Charger", selection: bind(\.charger)) {
                    Text("None").tag(BatteryState.BatteryCharger.none)
                    Text("AC Power").tag(BatteryState.BatteryCharger.ac)
                    Text("USB").tag(BatteryState.BatteryCharger.usb)
                    Text("Wireless").tag(BatteryState.BatteryCharger.wireless)
                }
                Picker("Status", selection: bind(\.status)) {
                    Text("Unknown").tag(BatteryState.BatteryStatus.unknown)
                    Text("Charging").tag(BatteryState.BatteryStatus.charging)
                    Text("Discharging").tag(BatteryState.BatteryStatus.discharging)
                    Text("Not Charging").tag(BatteryState.BatteryStatus.notCharging)
                    Text("Full").tag(BatteryState.BatteryStatus.full)
                }
                Picker("Health", selection: bind(\.health)) {
                    Text("Good").tag(BatteryState.BatteryHealth.good)
                    Text("Failed").tag(BatteryState.BatteryHealth.failed)
                    Text("Dead").tag(BatteryState.BatteryHealth.dead)
                    Text("Overvoltage").tag(BatteryState.BatteryHealth.overvoltage)
                    Text("Overheated").tag(BatteryState.BatteryHealth.overheated)
                }
            }
        }
        .formStyle(.grouped)
    }

    private func bind<T>(_ kp: WritableKeyPath<BatteryState, T>) -> Binding<T> {
        Binding(get: { model.battery[keyPath: kp] },
                set: { model.battery[keyPath: kp] = $0; model.pushBattery() })
    }
}

// MARK: - Cellular

private struct CellularPane: View {
    @Bindable var model: ControlsModel

    private static let types = [("gsm", "GSM"), ("hscsd", "HSCSD"), ("gprs", "GPRS"), ("edge", "EDGE"),
                                ("umts", "UMTS"), ("hsdpa", "HSDPA"), ("lte", "LTE"), ("5g", "5G"), ("full", "Full")]
    private static let states = [("home", "Home"), ("roaming", "Roaming"), ("searching", "Searching"),
                                 ("denied", "Denied (emergency only)"), ("unregistered", "Unregistered")]

    var body: some View {
        Form {
            Section("Network") {
                Picker("Network type", selection: $model.networkType) {
                    ForEach(Self.types, id: \.0) { Text($0.1).tag($0.0) }
                }
                Picker("Signal strength", selection: $model.signal) {
                    ForEach(Array(["None", "Poor", "Moderate", "Good", "Great"].enumerated()), id: \.offset) {
                        Text($0.element).tag($0.offset)
                    }
                }
                Toggle("Metered", isOn: $model.metered)
            }
            Section {
                Picker("Voice", selection: Binding(get: { model.voice }, set: { model.setVoice($0) })) {
                    ForEach(Self.states, id: \.0) { Text($0.1).tag($0.0) }
                }
                Picker("Data", selection: Binding(get: { model.data }, set: { model.setData($0) })) {
                    ForEach(Self.states, id: \.0) { Text($0.1).tag($0.0) }
                }
            } header: {
                Text("Registration")
            } footer: {
                Text("Android updates the signal bars within about 15 seconds.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - Camera

private struct CameraPane: View {
    let model: ControlsModel
    @State private var choosing: String?

    var body: some View {
        Form {
            if model.rearCamera != "virtualscene" {
                Section {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: "info.circle")
                        Text("The rear camera isn’t set to Virtual Scene, so these pictures won’t show.")
                        Spacer(minLength: 12)
                        Button("Use Virtual Scene") { model.useVirtualScene() }
                    }
                    .foregroundStyle(.secondary)
                }
            } else if model.cameraNeedsRestart {
                Section {
                    Label("Virtual Scene takes effect the next time \(model.avd.name) starts.", systemImage: "info.circle")
                        .foregroundStyle(.secondary)
                }
            }
            Section {
                poster("wall", "Wall")
                poster("table", "Table")
            } header: {
                Text("Virtual Scene Pictures")
            } footer: {
                Text("Pictures hang in the virtual room the rear camera looks at. Click a picture or drop an image on it to change it.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .fileImporter(isPresented: Binding(get: { choosing != nil }, set: { if !$0 { choosing = nil } }),
                      allowedContentTypes: [.png, .jpeg]) { result in
            if let spot = choosing, case .success(let url) = result { model.setPoster(spot, url) }
            choosing = nil
        }
    }

    /// The emulator's own picture, shown while nothing else is chosen.
    private static let defaultPoster = NSImage(contentsOf: SDK.root.appendingPathComponent("emulator/resources/poster.png"))

    private func poster(_ spot: String, _ title: String) -> some View {
        let custom = model.posters[spot]
        return HStack(spacing: 12) {
            Text(title)
            Spacer()
            Button { choosing = spot } label: {
                Group {
                    if let img = custom.flatMap(NSImage.init(contentsOf:)) ?? Self.defaultPoster {
                        Image(nsImage: img).resizable().scaledToFill()
                    } else {
                        Image(systemName: "photo").font(.title2).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(.quaternary)
                    }
                }
                .frame(width: 96, height: 64)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(.separator))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(custom == nil ? "Default picture. Click to choose another." : custom!.lastPathComponent)
            .dropDestination(for: URL.self) { urls, _ in
                guard let url = urls.first(where: { ["png", "jpg", "jpeg"].contains($0.pathExtension.lowercased()) })
                else { return false }
                model.setPoster(spot, url)
                return true
            }
            .contextMenu {
                Button("Choose Picture…") { choosing = spot }
                Button("Use Default Picture") { model.setPoster(spot, nil) }.disabled(custom == nil)
            }
            Button("Choose…") { choosing = spot }
        }
    }
}

// MARK: - Phone

private struct PhonePane: View {
    @Bindable var model: ControlsModel

    var body: some View {
        Form {
            Section {
                TextField("From", text: $model.number)
            } footer: {
                if let e = model.phoneError {
                    Text(e).font(.caption).foregroundStyle(.red)
                }
            }

            Section("Call") {
                LabeledContent(callText) {
                    HStack {
                        switch model.call {
                        case .idle:
                            Button("Call Device", systemImage: "phone.arrow.down.left") {
                                model.phone(.initCall, then: .active)
                            }
                        case .active, .held:
                            Button(model.call == .held ? "Resume" : "Hold",
                                   systemImage: model.call == .held ? "play.fill" : "pause.fill") {
                                model.call == .held ? model.phone(.takeCallOffHold, then: .active)
                                                    : model.phone(.placeCallOnHold, then: .held)
                            }
                            Button("End Call", systemImage: "phone.down.fill", role: .destructive) {
                                model.phone(.disconnectCall, then: .idle)
                            }
                        }
                    }
                }
            }

            Section("SMS") {
                TextField("Message", text: $model.smsText, axis: .vertical)
                    .lineLimit(3...6)
                HStack {
                    Spacer()
                    Button("Send Message", systemImage: "paperplane") { model.sendSms() }
                        .disabled(model.smsText.isEmpty)
                }
            }
        }
        .formStyle(.grouped)
    }

    private var callText: String {
        switch model.call {
        case .idle: "No call"
        case .active: "Call in progress"
        case .held: "On hold"
        }
    }
}

// MARK: - Sensors

private struct SensorsPane: View {
    let model: ControlsModel

    var body: some View {
        Form {
            Section("Environment") {
                ForEach(SensorSpec.all) { s in
                    LabeledContent(s.title) {
                        HStack {
                            Slider(value: value(s.type), in: s.range)
                            number(value(s.type), digits: s.digits)
                            Text(s.unit).foregroundStyle(.secondary).frame(width: 30, alignment: .leading)
                        }
                    }
                }
            }
            Section {
                ForEach(Array(["North", "East", "Up"].enumerated()), id: \.offset) { i, axis in
                    LabeledContent(axis) {
                        HStack {
                            number(value(.magneticField, i), digits: 2)
                            Text("µT").foregroundStyle(.secondary).frame(width: 30, alignment: .leading)
                        }
                    }
                }
            } header: {
                Text("Magnetic Field")
            }
        }
        .formStyle(.grouped)
    }

    private func value(_ t: PhysicalType, _ i: Int = 0) -> Binding<Double> {
        Binding(get: { model.sensor(t, i) }, set: { model.setSensor(t, i, $0) })
    }

    private func number(_ v: Binding<Double>, digits: Int) -> some View {
        TextField("", value: v, format: .number.precision(.fractionLength(digits)).grouping(.never))
            .labelsHidden()
            .multilineTextAlignment(.trailing)
            .monospacedDigit()
            .frame(width: 80)
    }
}

// MARK: - Fingerprint

private struct FingerprintPane: View {
    @Bindable var model: ControlsModel

    var body: some View {
        Form {
            Section {
                Picker("Finger", selection: $model.finger) {
                    ForEach(1...10, id: \.self) { Text("Finger \($0)").tag($0) }
                }
                LabeledContent("Sensor") {
                    Button("Touch Sensor", systemImage: "touchid") { model.touchFingerprint() }
                }
            } footer: {
                Text("To enroll a finger, start fingerprint setup in Android Settings ▸ Security and touch the sensor here each time it asks.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}
