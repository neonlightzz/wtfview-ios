import Foundation

struct GpsCoordinate: Codable, Equatable {
    var latitude: Double
    var longitude: Double
    var timestamp: Date
}

/// Finds GPS coordinates in the OSD text (port of WTFView-Android's GpsParser).
enum GpsParser {
    private static let labeledLat = try! NSRegularExpression(pattern: #"(?:LAT|LATITUDE)[:\s]*([-+]?\d{1,2}\.\d{4,8})\s*([NS])?"#, options: .caseInsensitive)
    private static let labeledLon = try! NSRegularExpression(pattern: #"(?:LON|LONG|LONGITUDE|LNG)[:\s]*([-+]?\d{1,3}\.\d{4,8})\s*([EW])?"#, options: .caseInsensitive)
    private static let cardinalLat = try! NSRegularExpression(pattern: #"([NS])\s*([-+]?\d{1,2}\.\d{4,8})|([-+]?\d{1,2}\.\d{4,8})\s*([NS])"#, options: .caseInsensitive)
    private static let cardinalLon = try! NSRegularExpression(pattern: #"([EW])\s*([-+]?\d{1,3}\.\d{4,8})|([-+]?\d{1,3}\.\d{4,8})\s*([EW])"#, options: .caseInsensitive)
    private static let generic = try! NSRegularExpression(pattern: #"[-+]?\d{1,3}\.\d{4,8}"#)

    static func parse(_ text: String) -> GpsCoordinate? {
        let ns = text as NSString
        let all = NSRange(location: 0, length: ns.length)
        func group(_ m: NSTextCheckingResult, _ i: Int) -> String? {
            let r = m.range(at: i)
            return r.location == NSNotFound ? nil : ns.substring(with: r)
        }
        func coord(_ lat: Double?, _ lon: Double?) -> GpsCoordinate? {
            guard let lat = lat, let lon = lon, isValid(lat, lon) else { return nil }
            return GpsCoordinate(latitude: lat, longitude: lon, timestamp: Date())
        }

        if let mLat = labeledLat.firstMatch(in: text, range: all), let mLon = labeledLon.firstMatch(in: text, range: all) {
            var lat = group(mLat, 1).flatMap(Double.init)
            if group(mLat, 2)?.uppercased() == "S", let v = lat { lat = -abs(v) }
            var lon = group(mLon, 1).flatMap(Double.init)
            if group(mLon, 2)?.uppercased() == "W", let v = lon { lon = -abs(v) }
            if let c = coord(lat, lon) { return c }
        }

        if let cLat = cardinalLat.firstMatch(in: text, range: all), let cLon = cardinalLon.firstMatch(in: text, range: all) {
            var lat = (group(cLat, 2) ?? group(cLat, 3)).flatMap(Double.init)
            if (group(cLat, 1) ?? group(cLat, 4))?.uppercased() == "S", let v = lat { lat = -abs(v) }
            var lon = (group(cLon, 2) ?? group(cLon, 3)).flatMap(Double.init)
            if (group(cLon, 1) ?? group(cLon, 4))?.uppercased() == "W", let v = lon { lon = -abs(v) }
            if let c = coord(lat, lon) { return c }
        }

        let numbers = generic.matches(in: text, range: all).compactMap { Double(ns.substring(with: $0.range)) }
        for i in 0..<numbers.count {
            for j in (i + 1)..<max(i + 1, numbers.count) {
                if let c = coord(numbers[i], numbers[j]) { return c }
            }
        }
        return nil
    }

    private static func isValid(_ lat: Double, _ lon: Double) -> Bool {
        guard abs(lat) <= 90, abs(lon) <= 180 else { return false }
        if abs(lat) < 0.0001 && abs(lon) < 0.0001 { return false }
        return abs(lat - lon) > 0.0001
    }
}
