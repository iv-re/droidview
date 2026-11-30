import SwiftUI

/// The app: a SwiftUI Devices window and SwiftUI menus. Device windows stay AppKit
/// (owned by AppDelegate) because they draw the phone themselves.
struct DroidViewApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        DevicesScene()
            .commands { AppCommands(state: .shared, model: .shared) }
        ControlsScene()
    }
}

struct DevicesScene: Scene {
    static let title = "Devices"

    var body: some Scene {
        Window(Self.title, id: "devices") {
            DevicesView(model: .shared)
        }
        .defaultSize(width: 920, height: 640)
        // Opened on demand (menu, Dock, ⇧⌘2), not at every launch next to the device.
        .defaultLaunchBehavior(.suppressed)
    }
}

struct AppCommands: Commands {
    let state: AppState
    let model: DevicesModel

    var body: some Commands {
        // File ▸ Device — every AVD by Android version, running ones checked.
        CommandGroup(replacing: .newItem) {
            Menu("Device") {
                if model.rows.isEmpty { Text(model.emptyListTitle) }
                ForEach(model.byOS, id: \.os) { os, rows in
                    Section(os) {
                        ForEach(rows) { r in
                            Toggle(r.avd.name, isOn: Binding(
                                get: { r.state != .shutDown },
                                set: { _ in model.open(r.id, []) }))
                        }
                    }
                }
            }
        }

        CommandMenu("Device") {
            let d = state.keyDevice
            Group {
                Button("Home") { d?.home() }.keyboardShortcut("h", modifiers: [.command, .shift])
                Button("Back") { d?.back() }.keyboardShortcut("b")
                Button("App Switcher") { d?.appSwitch() }.keyboardShortcut("a", modifiers: [.command, .shift])
                Divider()
                Button("Lock") { d?.power() }.keyboardShortcut("l")
                Button("Volume Up") { d?.volumeUp() }.keyboardShortcut(.upArrow)
                Button("Volume Down") { d?.volumeDown() }.keyboardShortcut(.downArrow)
                Divider()
                Button("Rotate Left") { d?.rotateLeft() }.keyboardShortcut(.leftArrow)
                Button("Rotate Right") { d?.rotateRight() }.keyboardShortcut(.rightArrow)
                Divider()
                Button("Save Screenshot") { d?.screenshot() }.keyboardShortcut("s")
            }
            .disabled(d == nil)
            Divider()
            ControlsCommand(avdID: d?.avd.id)
        }

        CommandGroup(before: .windowList) {
            DevicesCommand()
            Divider()
        }

        CommandGroup(after: .windowSize) {
            let d = state.keyDevice
            Divider()
            Button("Physical Size") { d?.physicalSize() }.keyboardShortcut("1").disabled(d == nil)
            Button("Fit Screen") { d?.fitScreen() }.keyboardShortcut("2").disabled(d == nil)
        }
    }
}

/// Window ▸ Devices (⇧⌘2). Also opened from AppKit (Dock, launch) through `AppState.openDevices`.
private struct DevicesCommand: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        // Built at launch: hand AppKit a direct way to open the window.
        let _ = register()
        Button(DevicesScene.title) { openWindow(id: "devices") }
            .keyboardShortcut("2", modifiers: [.command, .shift])
    }

    private func register() {
        let open = openWindow
        AppState.shared.openDevices = { open(id: "devices") }
    }
}
