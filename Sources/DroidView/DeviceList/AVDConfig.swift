import Foundation
import Observation

/// An AVD's config.ini, edited in place: unknown keys, order and comments are kept.
@Observable
final class AVDConfig {
    let url: URL
    @ObservationIgnored private var lines: [String]
    private(set) var values: [String: String]

    init(_ avd: AVDInfo) {
        url = avd.directory.appendingPathComponent("config.ini")
        let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        lines = text.components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }
        values = readIni(url)
    }

    subscript(key: String) -> String? { values[key] }

    func set(_ key: String, _ value: String) {
        guard values[key] != value else { return }
        values[key] = value
        let line = "\(key)=\(value)"
        if let i = lines.firstIndex(where: { $0.split(separator: "=", maxSplits: 1).first?.trimmingCharacters(in: .whitespaces) == key }) {
            lines[i] = line
        } else {
            lines.append(line)
        }
        try? (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
    }

    /// ABIs the system image runs, e.g. ["x86_64", "arm64-v8a"] (the rest are translated).
    var imageABIs: [String] {
        guard let dir = values["image.sysdir.1"] else { return [] }
        let prop = readIni(SDK.root.appendingPathComponent(dir).appendingPathComponent("build.prop"))
        return (prop["ro.system.product.cpu.abilist"] ?? prop["ro.product.cpu.abilist"] ?? "")
            .split(separator: ",").map(String.init)
    }
}
