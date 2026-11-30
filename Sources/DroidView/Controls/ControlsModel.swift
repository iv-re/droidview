import Foundation
import NIOCore
import Observation

typealias BatteryState = Android_Emulation_Control_BatteryState
typealias PhysicalType = Android_Emulation_Control_PhysicalModelValue.PhysicalType
typealias PhoneOperation = Android_Emulation_Control_PhoneCall.Operation
typealias PhoneResponse = Android_Emulation_Control_PhoneResponse.Response

/// State of one device's Extended Controls window, read from and pushed to the emulator.
/// Main thread only; gRPC answers hop back to main.
@Observable
final class ControlsModel {
    let avd: AVDInfo

    /// Set by the device window once it is connected, cleared when it closes.
    @ObservationIgnored weak var client: EmulatorClient? {
        didSet {
            connected = client != nil
            if client == nil { cameraNeedsRestart = false }
            if client != nil { load() }
        }
    }
    private(set) var connected = false
    /// adb serial ("emulator-5554") for console-only settings (cellular, camera scene).
    @ObservationIgnored var serial: String?

    init(avd: AVDInfo) { self.avd = avd }

    /// One model per AVD, shared by its device window (which sets the client) and the
    /// Extended Controls scene.
    private static var byID: [String: ControlsModel] = [:]
    static func `for`(_ id: String) -> ControlsModel {
        if let m = byID[id] { return m }
        let m = ControlsModel(avd: AVDInfo.load(id: id))
        byID[id] = m
        return m
    }

    /// Re-reads what the emulator reports (it may have changed from elsewhere, e.g. adb).
    func load() {
        guard let c = client else { return }
        c.battery().whenSuccess { b in DispatchQueue.main.async { [weak self] in self?.battery = b } }
        for s in SensorSpec.all.map(\.type) + [.magneticField] {
            c.physical(s).whenSuccess { v in DispatchQueue.main.async { [weak self] in self?.sensors[s] = v } }
        }
        rearCamera = AVDConfig(avd)["hw.camera.back"] ?? "emulated"
        guard let serial else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            let status = ADB.run(["-s", serial, "emu", "gsm", "status"]) ?? ""
            func state(_ key: String) -> String? {
                status.split(separator: "\n").first { $0.contains(key) }
                    .flatMap { $0.split(separator: ":").last?.trimmingCharacters(in: .whitespaces) }
            }
            DispatchQueue.main.async { [weak self] in
                if let v = state("voice state") { self?.voice = v }
                if let v = state("data state") { self?.data = v }
            }
        }
    }

    /// Emulator console command through `adb emu`, off the main thread.
    private func console(_ args: String...) {
        guard let serial else { return }
        DispatchQueue.global(qos: .userInitiated).async { _ = ADB.run(["-s", serial, "emu"] + args) }
    }

    // MARK: - Cellular
    // The console can't report network type, signal or meterness back, so those start
    // at the emulator's own defaults and are remembered while the app runs.

    var networkType = "full" { didSet { pushNetwork() } }
    var signal = 2 { didSet { console("gsm", "signal-profile", "\(signal)") } }
    var voice = "home"
    var data = "home"
    var metered = true { didSet { console("gsm", "meter", metered ? "on" : "off") } }

    func setVoice(_ v: String) { voice = v; console("gsm", "voice", v) }
    func setData(_ v: String) { data = v; console("gsm", "data", v) }

    /// A network type is a speed plus the latency that goes with it.
    private func pushNetwork() {
        let delay = switch networkType {
        case "gsm", "hscsd", "gprs": "gprs"
        case "edge": "edge"
        case "umts": "umts"
        default: "none"
        }
        console("network", "speed", networkType)
        console("network", "delay", delay)
    }

    // MARK: - Camera (virtual scene)

    /// hw.camera.back: the posters only show when it is "virtualscene".
    private(set) var rearCamera = "emulated"
    /// Switched to Virtual Scene here while running: the emulator reads it at the next boot.
    private(set) var cameraNeedsRestart = false

    func useVirtualScene() {
        AVDConfig(avd).set("hw.camera.back", "virtualscene")
        rearCamera = "virtualscene"
        cameraNeedsRestart = connected
    }
    /// Posters chosen in this session; nil is the emulator's default picture.
    var posters: [String: URL] = [:]

    func setPoster(_ spot: String, _ url: URL?) {
        posters[spot] = url
        if let url { console("virtualscene-image", spot, url.path) } else { console("virtualscene-image", spot) }
    }

    // MARK: - Battery

    var battery = BatteryState()

    func pushBattery() {
        battery.hasBattery_p = true
        battery.isPresent = true
        client?.setBattery(battery)
    }

    // MARK: - Sensors

    /// Last known values per sensor: one number, three for the magnetic field.
    var sensors: [PhysicalType: [Float]] = [:]

    func sensor(_ t: PhysicalType, _ i: Int = 0) -> Double {
        let v = sensors[t] ?? []
        return i < v.count ? Double(v[i]) : 0
    }

    func setSensor(_ t: PhysicalType, _ i: Int = 0, _ value: Double) {
        var v = sensors[t] ?? []
        let n = t == .magneticField ? 3 : 1
        if v.count < n { v += Array(repeating: 0, count: n - v.count) }
        guard v[i] != Float(value) else { return }
        v[i] = Float(value)
        sensors[t] = v
        client?.setPhysical(t, v)
    }

    // MARK: - Phone

    enum CallState { case idle, active, held }

    var call = CallState.idle
    var number = "(650) 555-1212"
    var smsText = "Hello from DroidView!"
    var phoneError: String?

    /// The emulator's modem wants plain digits (an optional leading +).
    private var dialNumber: String {
        let t = number.trimmingCharacters(in: .whitespaces)
        return (t.hasPrefix("+") ? "+" : "") + t.filter(\.isNumber)
    }

    func phone(_ op: PhoneOperation, then next: CallState) {
        guard let c = client else { return }
        handle(c.phone(op, number: dialNumber)) { [weak self] r in
            if r == .ok { self?.call = next }
            if r == .invalidAction { self?.call = .idle }   // the call ended on the device
        }
    }

    func sendSms() {
        guard let c = client else { return }
        handle(c.sms(from: dialNumber, text: smsText)) { _ in }
    }

    private func handle(_ f: EventLoopFuture<PhoneResponse>, _ done: @escaping (PhoneResponse) -> Void) {
        f.whenComplete { result in
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                switch result {
                case .success(let r):
                    self.phoneError = Self.describe(r)
                    done(r)
                case .failure:
                    self.phoneError = "The emulator did not answer."
                }
            }
        }
    }

    private static func describe(_ r: PhoneResponse) -> String? {
        switch r {
        case .ok: nil
        case .badNumber: "That phone number isn’t valid."
        case .invalidAction: "There is no call to do that with."
        case .radioOff: "The device’s radio is off. Turn off Airplane Mode."
        default: "The emulator couldn’t do that."
        }
    }

    // MARK: - Fingerprint

    var finger = 1

    /// A short touch: finger down, then lifted, like tapping the sensor.
    func touchFingerprint() {
        guard let c = client else { return }
        let id = finger
        c.fingerprint(id: id, touching: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak c] in c?.fingerprint(id: id, touching: false) }
    }
}

/// An environment sensor with a single value, as the emulator's own panel ranges it.
struct SensorSpec: Identifiable {
    let type: PhysicalType
    let title: String
    let unit: String
    let range: ClosedRange<Double>
    let digits: Int
    var id: Int { type.rawValue }

    static let all: [SensorSpec] = [
        .init(type: .temperature, title: "Ambient temperature", unit: "°C", range: -273.1...100, digits: 1),
        .init(type: .proximity, title: "Proximity", unit: "cm", range: 0...10, digits: 1),
        .init(type: .light, title: "Light", unit: "lux", range: 0...40000, digits: 0),
        .init(type: .pressure, title: "Pressure", unit: "hPa", range: 0...1100, digits: 1),
        .init(type: .humidity, title: "Relative humidity", unit: "%", range: 0...100, digits: 1),
    ]
}
