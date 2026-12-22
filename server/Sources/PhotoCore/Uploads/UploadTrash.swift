import Foundation
import GRDB

public enum UploadDeleteError: Error, Equatable, CustomStringConvertible {
    case notFound(String), notAnUpload(String), fileError(String)
    public var description: String {
        switch self {
        case .notFound(let id): "Photo \(id) doesn't exist."
        case .notAnUpload(let name): "\(name) isn't an upload. Only uploaded photos can be deleted; the library is never changed."
        case .fileError(let why): "Couldn't move or delete the file: \(why)"
        }
    }
}

public struct TrashItem: Codable, Sendable {
    public var asset: CatalogAsset
    /// When it was deleted, ISO-8601 UTC.
    public var trashedAt: String
    /// Only hidden: its files (not uploads) are where they were.
    public var virtual: Bool = false
}

/// The Trash for deleted uploads, kept in the uploads folder itself: deleting moves a photo's files
/// to `<uploads>/.trash/<id>/<original path>` (hidden, so scans ignore it) and hides the photo.
/// Restoring moves them back; deleting for good (only by hand) removes them from disk.
/// Photos with any file outside the uploads folder (i.e. in the library) are refused. The same photo may
/// turn up in another source while its upload is in the Trash: then only the upload's files are put back
/// or deleted (and the photo stays in the Trash, hidden). The library is never touched.
public enum UploadTrash {
    public static let dirName = ".trash"

    static func trashedRel(_ id: String, _ rel: String) -> String { "\(dirName)/\(id)/\(rel)" }
    static func originalRel(_ id: String, _ rel: String) -> String {
        let prefix = "\(dirName)/\(id)/"
        return rel.hasPrefix(prefix) ? String(rel.dropFirst(prefix.count)) : rel
    }

    /// Moves uploaded photos to the Trash.
    public static func trash(ids: [String], db: AppDatabase, uploadsRoot: URL) throws -> [String] {
        let already = Set(try db.writer.read { try String.fetchAll($0, sql: "SELECT assetId FROM trash") })
        let ids = Array(Set(ids).subtracting(already))
        guard !ids.isEmpty else { return [] }
        let (files, motions) = try check(ids: ids, db: db)
        let root = try rootURL(uploadsRoot)
        try relocate(files: files, motions: motions, root: root, db: db) { id, rel in trashedRel(id, rel) } record: { d in
            for id in ids {
                try d.execute(sql: "INSERT OR IGNORE INTO trash (assetId, trashedAt) VALUES (?, ?)", arguments: [id, Date()])
                try ChangeLog.record(d, entity: "asset", id: id, op: "update")
            }
        }
        return ids
    }

    /// Puts photos back where they were (albums, favourites and edits were kept).
    public static func restore(ids: [String], db: AppDatabase, uploadsRoot: URL) throws -> [String] {
        let inTrash = Set(try db.writer.read { try String.fetchAll($0, sql: "SELECT assetId FROM trash WHERE virtual = 0") })
        let ids = Array(Set(ids).intersection(inTrash))
        guard !ids.isEmpty else { return [] }
        let (files, motions, _) = try uploadParts(ids: ids, db: db)
        let root = try rootURL(uploadsRoot)
        try relocate(files: files, motions: motions, root: root, db: db) { id, rel in
            freeRel(originalRel(id, rel), root: root)
        } record: { d in
            for id in ids {
                try d.execute(sql: "DELETE FROM trash WHERE assetId = ?", arguments: [id])
                try ChangeLog.record(d, entity: "asset", id: id, op: "update")
            }
        }
        // the emptied folders under .trash/<id>/ (and .trash itself once empty)
        let left = files.flatMap { [$0.relPath] + ($0.sidecarRelPath.map { [$0] } ?? []) } + motions.map(\.relPath)
        for rel in left { removeEmptyDirs(from: root.appendingPathComponent((rel as NSString).deletingLastPathComponent), upTo: root) }
        return ids
    }

    /// Everything in the Trash, most recently deleted first.
    public static func list(db: AppDatabase) throws -> [TrashItem] {
        try db.writer.read { d in
            // photos deleted for good stay hidden but aren't in the Trash
            let rows = Dictionary(uniqueKeysWithValues: try Row.fetchAll(d, sql: "SELECT assetId, trashedAt, virtual FROM trash WHERE forever = 0").map {
                ($0["assetId"] as String, ($0["trashedAt"] as Date, $0["virtual"] as Bool))
            })
            return try CatalogService.catalogAssets(d, ids: nil, trashed: true)
                .compactMap { a in rows[a.id].map { (a, $0) } }
                .sorted { $0.1.0 > $1.1.0 }
                .map { TrashItem(asset: $0.0, trashedAt: CatalogService.iso.string(from: $0.1.0), virtual: $0.1.1) }
        }
    }

    /// Deletes photos in the Trash from disk (all of them when `ids` is nil). Others are ignored. Returns
    /// those gone for good: one that is also in another source stays in the Trash, hidden.
    public static func deleteForever(ids: [String]?, db: AppDatabase, uploadsRoot: URL) throws -> [String] {
        let inTrash = Set(try db.writer.read { try String.fetchAll($0, sql: "SELECT assetId FROM trash WHERE virtual = 0") })
        let chosen = ids.map { Set($0).intersection(inTrash) } ?? inTrash
        return try purge(ids: Array(chosen), db: db, uploadsRoot: uploadsRoot)
    }

    /// The photos' files and catalog rows, after checking every one is an upload.
    static func check(ids: [String], db: AppDatabase) throws -> ([FileRow], [MotionRow]) {
        try db.writer.read { d -> ([FileRow], [MotionRow]) in
            var files: [FileRow] = []
            for id in ids {
                let rows = try FileRow.filter(Column("assetId") == id).fetchAll(d)
                guard !rows.isEmpty else { throw UploadDeleteError.notFound(id) }
                if let outside = rows.first(where: { $0.root != Roots.uploads }) {
                    throw UploadDeleteError.notAnUpload((outside.relPath as NSString).lastPathComponent)
                }
                files += rows
            }
            let motions = try MotionRow.filter(ids.contains(Column("assetId"))).fetchAll(d)
            if let outside = motions.first(where: { $0.root != Roots.uploads }) {
                throw UploadDeleteError.notAnUpload((outside.relPath as NSString).lastPathComponent)
            }
            return (files, motions)
        }
    }

    /// The files in the uploads folder of photos in the Trash (some may have vanished), and which of the
    /// photos also have files in other sources.
    static func uploadParts(ids: [String], db: AppDatabase) throws -> (files: [FileRow], motions: [MotionRow], elsewhere: Set<String>) {
        try db.writer.read { d in
            let files = try FileRow.filter(ids.contains(Column("assetId"))).fetchAll(d)
            let motions = try MotionRow.filter(ids.contains(Column("assetId")) && Column("root") == Roots.uploads).fetchAll(d)
            return (files.filter { $0.root == Roots.uploads }, motions, Set(files.filter { $0.root != Roots.uploads }.map(\.assetId)))
        }
    }

    static func rootURL(_ uploadsRoot: URL) throws -> URL { uploadsRoot.standardizedFileURL.resolvingSymlinksInPath() }

    /// A path inside the uploads folder (refuses anything that would escape it).
    static func inside(_ root: URL, _ rel: String) throws -> URL {
        let url = root.appendingPathComponent(rel).standardizedFileURL
        guard url.path.hasPrefix(root.path + "/") else { throw UploadDeleteError.notAnUpload(rel) }
        return url
    }

    /// `rel`, or `name (2).ext`… when something else already took that place.
    static func freeRel(_ rel: String, root: URL) -> String {
        let dir = (rel as NSString).deletingLastPathComponent
        let name = UploadPlacer.freeName((rel as NSString).lastPathComponent, in: root.appendingPathComponent(dir, isDirectory: true))
        return dir.isEmpty ? name : dir + "/" + name
    }

    /// Puts right what a crash between moving a photo's files and saving the move (`relocate`) left
    /// half done: each file goes where the database says it is when it's missing there and is at the
    /// other place. Out of `.trash/<id>/` when the trashing wasn't saved; back into it when the
    /// restoring wasn't (only the same file: another may have taken its place meanwhile). Run at startup.
    @discardableResult
    public static func reconcile(db: AppDatabase, uploadsRoot: URL) throws -> Int {
        let root = try rootURL(uploadsRoot)
        let fm = FileManager.default
        let trashDirs = Set((try? fm.contentsOfDirectory(atPath: root.appendingPathComponent(dirName).path)) ?? [])
        let (files, motions, inTrash) = try db.writer.read { d in
            let inTrash = Set(try String.fetchAll(d, sql: "SELECT assetId FROM trash WHERE virtual = 0"))
            let ids = Array(trashDirs.union(inTrash))
            return (try FileRow.filter(ids.contains(Column("assetId")) && Column("root") == Roots.uploads).fetchAll(d),
                    try MotionRow.filter(ids.contains(Column("assetId")) && Column("root") == Roots.uploads).fetchAll(d),
                    inTrash)
        }
        var moved = 0
        func settle(_ id: String, _ rel: String, size: Int64? = nil, mtime: Double? = nil) {
            let trashed = inTrash.contains(id)
            let other = trashed ? originalRel(id, rel) : trashedRel(id, rel)
            guard other != rel, let at = try? inside(root, rel), let from = try? inside(root, other),
                  !fm.fileExists(atPath: at.path), fm.fileExists(atPath: from.path) else { return }
            if trashed, let size, let mtime, !LocalOriginalStore.matches(from, size: size, mtime: mtime) { return }
            do {
                try fm.createDirectory(at: at.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.moveItem(at: from, to: at)
                removeEmptyDirs(from: from.deletingLastPathComponent(), upTo: root)
                moved += 1
            } catch {
                FileHandle.standardError.write(Data("Trash: could not move \(other) back to \(rel): \(error)\n".utf8))
            }
        }
        for f in files {
            settle(f.assetId, f.relPath, size: f.size, mtime: f.mtime)
            if let s = f.sidecarRelPath { settle(f.assetId, s) }
        }
        for m in motions { settle(m.assetId, m.relPath, size: m.size, mtime: m.mtime) }
        return moved
    }

    /// Moves the photos' files (photo, sidecar, Live Photo clip) to `target(id, relPath)` and updates
    /// their rows in the same step as `record`. Moves already made are undone if one fails.
    static func relocate(files: [FileRow], motions: [MotionRow], root: URL, db: AppDatabase,
                         target: (String, String) -> String, record: @escaping (Database) throws -> Void) throws {
        var moved: [(from: URL, to: URL)] = []
        func move(_ id: String, _ rel: String) throws -> String {
            let newRel = target(id, rel)
            let from = try inside(root, rel), to = try inside(root, newRel)
            if FileManager.default.fileExists(atPath: from.path) {
                try FileManager.default.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
                try FileManager.default.moveItem(at: from, to: to)
                moved.append((from, to))
            }
            return newRel
        }
        var newFiles: [FileRow] = [], newMotions: [MotionRow] = []
        do {
            for var f in files {
                f.relPath = try move(f.assetId, f.relPath)
                f.sidecarRelPath = try f.sidecarRelPath.map { try move(f.assetId, $0) }
                newFiles.append(f)
            }
            for m in motions {
                var n = m
                n.relPath = try move(m.assetId, m.relPath)
                newMotions.append(n)
            }
            try db.writer.write { d in
                for f in newFiles { try f.update(d) }
                for m in newMotions { try m.update(d) }
                try record(d)
            }
        } catch {
            for m in moved.reversed() { try? FileManager.default.moveItem(at: m.to, to: m.from) }
            if let e = error as? UploadDeleteError { throw e }
            throw UploadDeleteError.fileError(error.localizedDescription)
        }
    }

    /// Removes `dir` and then its parents while they are empty (ignoring .DS_Store), never `root` itself.
    static func removeEmptyDirs(from dir: URL, upTo root: URL) {
        var dir = dir.standardizedFileURL
        let fm = FileManager.default
        while dir.path.hasPrefix(root.path + "/") {
            guard let names = try? fm.contentsOfDirectory(atPath: dir.path), names.allSatisfy({ $0 == ".DS_Store" }) else { return }
            guard (try? fm.removeItem(at: dir)) != nil else { return }
            dir = dir.deletingLastPathComponent().standardizedFileURL
        }
    }

    /// Deletes the files from disk, then the photos leave the catalog (those also in another source stay
    /// in the Trash as hidden photos).
    static func purge(ids: [String], db: AppDatabase, uploadsRoot: URL) throws -> [String] {
        let ids = Array(Set(ids))
        guard !ids.isEmpty else { return [] }
        let root = try rootURL(uploadsRoot)
        let (files, motions, elsewhere) = try uploadParts(ids: ids, db: db)
        var urls: [URL] = []
        for f in files {
            urls.append(try inside(root, f.relPath))
            if let s = f.sidecarRelPath { urls.append(try inside(root, s)) }
        }
        for m in motions { urls.append(try inside(root, m.relPath)) }

        // 1. Files off the disk (already gone is fine), then their emptied folders.
        for url in urls where FileManager.default.fileExists(atPath: url.path) {
            do { try FileManager.default.removeItem(at: url) } catch {
                throw UploadDeleteError.fileError(error.localizedDescription)
            }
        }
        for url in urls { removeEmptyDirs(from: url.deletingLastPathComponent(), upTo: root) }
        for f in files {
            let original = (originalRel(f.assetId, f.relPath) as NSString).deletingLastPathComponent
            if !original.isEmpty { removeEmptyDirs(from: root.appendingPathComponent(original), upTo: root) }
        }

        let gone = ids.filter { !elsewhere.contains($0) }
        // 2. Catalog: the photos, their album memberships, edits, faces, clips; then emptied folders.
        try db.writer.write { d in
            try AssetPurge.purge(gone, d)
            for f in files where elsewhere.contains(f.assetId) { try f.delete(d) }
            for m in motions where elsewhere.contains(m.assetId) { try m.delete(d) }
            for id in elsewhere {
                try d.execute(sql: "UPDATE trash SET virtual = 1 WHERE assetId = ?", arguments: [id])
                try ChangeLog.record(d, entity: "asset", id: id, op: "update")
            }

            var candidates = Set(files.map(\.folderId))
            while !candidates.isEmpty {
                var parents = Set<Int64>()
                for fid in candidates {
                    guard let f = try Folder.fetchOne(d, key: fid), f.root == Roots.uploads, !f.relPath.isEmpty,
                          !FileManager.default.fileExists(atPath: root.appendingPathComponent(f.relPath).path),
                          try FileRow.filter(Column("folderId") == fid).fetchCount(d) == 0,
                          try Folder.filter(Column("parentId") == fid).fetchCount(d) == 0 else { continue }
                    try f.delete(d)
                    try ChangeLog.record(d, entity: "folder", id: String(fid), op: "delete")
                    if let p = f.parentId { parents.insert(p) }
                }
                candidates = parents
            }
        }
        return gone
    }
}
