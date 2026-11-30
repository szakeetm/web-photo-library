import Foundation

/// Every folder on this Mac the app reads from or writes to, for the one rule they share: none may
/// contain another (a photo would be indexed twice, uploads would land in a read-only source, the
/// cache would be scanned as photos…). Used wherever such a folder is chosen or moved, and to keep
/// folder exports out of all of them.
public enum SourcePaths {
    public struct Entry: Sendable, Equatable {
        /// The source's root name (`Roots.library`, `Roots.uploads`, `folder-N`, `photos-N`), or `data`.
        public let root: String
        /// How a message names it: "the uploads folder", "a Photos library"…
        public let label: String
        public let path: String
    }

    public static let dataRoot = "data"

    public static func all(_ settings: SettingsStore, dataDir: URL) throws -> [Entry] {
        var out = [Entry(root: dataRoot, label: "the app's data location", path: dataDir.path)]
        if let lib = try settings.get(.libraryPath) { out.append(Entry(root: Roots.library, label: "the library folder", path: lib)) }
        if let up = try settings.get(.uploadsPath) { out.append(Entry(root: Roots.uploads, label: "the uploads folder", path: up)) }
        out += try LocalFolders.all(settings).map { Entry(root: $0.root, label: "another library folder", path: $0.path) }
        out += try PhotosLibraries.all(settings).map { Entry(root: $0.root, label: "a Photos library", path: $0.path) }
        return out
    }

    /// The first folder `path` would overlap (equal, inside or containing), leaving out `except`
    /// (the source being changed).
    public static func overlap(_ path: String, _ settings: SettingsStore, dataDir: URL, except: Set<String> = []) throws -> Entry? {
        try all(settings, dataDir: dataDir).first { !except.contains($0.root) && PathOverlap.overlaps($0.path, path) }
    }
}
