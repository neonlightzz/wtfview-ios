import Foundation

/// User preferences (mirrors WTFView-Android's settings dialog).
final class Settings {
    static let shared = Settings()
    private let d = UserDefaults.standard

    private init() {
        d.register(defaults: [
            "host": "192.168.243.1",
            "port": 8554,
            "osd": true,
            "hdOsd": false,
            "auHud": true,
            "stretch": false,
        ])
    }

    var host: String { get { d.string(forKey: "host") ?? "192.168.243.1" } set { d.set(newValue, forKey: "host") } }
    var port: UInt16 { get { UInt16(clamping: d.integer(forKey: "port")) } set { d.set(Int(newValue), forKey: "port") } }
    var osdEnabled: Bool { get { d.bool(forKey: "osd") } set { d.set(newValue, forKey: "osd") } }
    var hdOsdFont: Bool { get { d.bool(forKey: "hdOsd") } set { d.set(newValue, forKey: "hdOsd") } }
    var auHudEnabled: Bool { get { d.bool(forKey: "auHud") } set { d.set(newValue, forKey: "auHud") } }
    var stretch: Bool { get { d.bool(forKey: "stretch") } set { d.set(newValue, forKey: "stretch") } }

    var lastGps: GpsCoordinate? {
        get { d.data(forKey: "lastGps").flatMap { try? JSONDecoder().decode(GpsCoordinate.self, from: $0) } }
        set { d.set(newValue.flatMap { try? JSONEncoder().encode($0) }, forKey: "lastGps") }
    }
}
