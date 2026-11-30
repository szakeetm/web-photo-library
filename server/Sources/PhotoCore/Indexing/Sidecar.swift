import Foundation

public struct SidecarData: Sendable, Equatable {
    public var takenAt: Date?
    public var lat: Double?
    public var lon: Double?
    public var description: String?
    public var favorited: Bool?
    /// Google Photos "archived": true (absent when not archived).
    public var archived: Bool?
}

/// Finds the Google Takeout JSON sidecar for an image among the entries of its directory.
public enum SidecarLocator {
    static let supplemental = "supplemental-metadata"
    static let editedSuffixes = ["-edited", "-bearbeitet", "-modifié", "-editado", "-modificato", "-modifie"]
    static let minTruncatedStem = 30

    public static func sidecar(for imageName: String, in dirEntries: Set<String>) -> String? {
        sidecar(for: imageName, in: Directory(dirEntries))
    }

    /// A folder's JSON files, indexed once for all its photos (a Takeout folder can hold thousands).
    public struct Directory: Sendable {
        /// NFC spelling → the on-disk one
        let byNFC: [String: String]
        /// Truncated long names: the first `minTruncatedStem` characters of a stem → (json, stem).
        let longStems: [String: [(key: String, stem: String)]]

        public init(_ entries: Set<String>) {
            var byNFC: [String: String] = [:]
            for e in entries where e.lowercased().hasSuffix(".json") { byNFC[SidecarLocator.nfc(e)] = e }
            var longStems: [String: [(key: String, stem: String)]] = [:]
            for key in byNFC.keys {
                let s = SidecarLocator.jsonStem(key)
                if s.count >= SidecarLocator.minTruncatedStem { longStems[String(s.prefix(SidecarLocator.minTruncatedStem)), default: []].append((key, s)) }
            }
            self.byNFC = byNFC
            self.longStems = longStems
        }
    }

    public static func sidecar(for imageName: String, in dir: Directory) -> String? {
        // Compare in NFC; map back to the on-disk spelling.
        let name = nfc(imageName)
        guard let hit = locate(name, in: dir) else { return nil }
        return dir.byNFC[hit]
    }

    static func nfc(_ s: String) -> String { s.precomposedStringWithCanonicalMapping }

    private static func locate(_ name: String, in dir: Directory) -> String? {
        if let direct = direct(name, counter: nil, jsons: dir.byNFC) { return direct }

        // Duplicate counter: "B(k).ext" ↔ "B.ext(k).json"
        if let (base, k, ext) = splitCounter(name),
           let hit = direct(base + ext, counter: k, jsons: dir.byNFC) { return hit }

        // Edited copies use the original's sidecar.
        let (stem, ext) = splitExt(name)
        for suffix in editedSuffixes where stem.lowercased().hasSuffix(suffix) {
            let original = String(stem.dropLast(suffix.count)) + ext
            if let hit = locate(original, in: dir) { return hit }
        }

        // Truncated long names: a unique json whose stem is a long-enough prefix of the name.
        let matches = (dir.longStems[String(name.prefix(minTruncatedStem))] ?? []).filter { $0.stem != name && name.hasPrefix($0.stem) }
        return matches.count == 1 ? matches.first?.key : nil
    }

    private static func direct(_ name: String, counter: String?, jsons: [String: String]) -> String? {
        let c = counter.map { "(\($0))" } ?? ""
        for candidate in ["\(name)\(c).json", "\(name).\(supplemental)\(c).json"] where jsons[candidate] != nil {
            return candidate
        }
        // Truncated "supplemental-metadata" suffix, e.g. "IMG.jpg.supplemental-metad.json": each length
        // looked up (the first by name when several are there), not every json of the folder tried.
        return (1..<supplemental.count).map { "\(name).\(supplemental.prefix($0))\(c).json" }
            .filter { jsons[$0] != nil }.min()
    }

    private static func splitExt(_ name: String) -> (String, String) {
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return (name, "") }
        return (String(name[..<dot]), String(name[dot...]))
    }

    /// "B(12).ext" → ("B", "12", ".ext")
    private static func splitCounter(_ name: String) -> (String, String, String)? {
        let (stem, ext) = splitExt(name)
        guard stem.hasSuffix(")"), let open = stem.lastIndex(of: "(") else { return nil }
        let digits = stem[stem.index(after: open)..<stem.index(before: stem.endIndex)]
        guard !digits.isEmpty, digits.allSatisfy(\.isNumber) else { return nil }
        return (String(stem[..<open]), String(digits), ext)
    }

    /// Strips ".json", a trailing "(k)" counter and a (possibly truncated) supplemental-metadata part.
    fileprivate static func jsonStem(_ key: String) -> String {
        var s = String(key.dropLast(5))
        if let (base, _, ext) = splitCounter(s + ".x"), ext == ".x" { s = base }
        if let dot = s.lastIndex(of: ".") {
            let tail = s[s.index(after: dot)...]
            if !tail.isEmpty && supplemental.hasPrefix(tail) { s = String(s[..<dot]) }
        }
        return s
    }
}

public enum SidecarParser {
    private struct Raw: Decodable {
        struct Time: Decodable { let timestamp: String? }
        struct Geo: Decodable { let latitude: Double?; let longitude: Double? }
        let photoTakenTime: Time?
        let geoData: Geo?
        let geoDataExif: Geo?
        let description: String?
        let favorited: Bool?
        let archived: Bool?
    }

    public static func parse(_ data: Data) -> SidecarData? {
        guard let raw = try? JSONDecoder().decode(Raw.self, from: data) else { return nil }
        var out = SidecarData()
        if let ts = raw.photoTakenTime?.timestamp, let secs = Double(ts), secs > 0 {
            out.takenAt = Date(timeIntervalSince1970: secs)
        }
        for geo in [raw.geoData, raw.geoDataExif] {
            if let la = geo?.latitude, let lo = geo?.longitude, !(la == 0 && lo == 0) {
                out.lat = la; out.lon = lo
                break
            }
        }
        if let d = raw.description?.trimmingCharacters(in: .whitespacesAndNewlines), !d.isEmpty { out.description = d }
        out.favorited = raw.favorited
        out.archived = raw.archived
        return out
    }
}
